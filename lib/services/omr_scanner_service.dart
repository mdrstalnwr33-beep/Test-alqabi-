import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as imglib;
import 'package:tesseract_ocr/ocr_engine_config.dart';
import 'package:tesseract_ocr/tesseract_ocr.dart';

import '../models/exam.dart';
import 'omr_sheet_service.dart';

class ScanPoint {
  const ScanPoint(this.x, this.y);
  final double x;
  final double y;
}

class OmrReadout {
  const OmrReadout({
    required this.answers,
    required this.ambiguousQuestions,
    required this.blankQuestions,
    this.studentName = '',
    this.seatNumber = '',
    this.variantCode = '',
    this.questionNumbers = const [],
    this.optionDisplayIndex = const [],
    this.questionOrder = const [],
    this.variantAnswerKey = const [],
    this.warpedImageBytes,
    this.displayedMarkedOptions = const [],
  });

  final List<int?> answers;
  final List<int> ambiguousQuestions;
  final List<int> blankQuestions;
  final String studentName;
  final String seatNumber;
  final String variantCode;
  final List<int> questionNumbers;
  final List<List<int>> optionDisplayIndex;
  final List<int> questionOrder;
  final List<int?> variantAnswerKey;
  final Uint8List? warpedImageBytes;
  final List<List<int>> displayedMarkedOptions;

  bool get isAbsent =>
      answers.every((answer) => answer == null) && ambiguousQuestions.isEmpty;
}

class OmrScannerService {
  OmrScannerService({
    Future<String> Function(imglib.Image)? variantCodeReader,
    Future<(String, String)> Function(imglib.Image)? identityReader,
  })  : _variantCodeReader = variantCodeReader,
        _identityReader = identityReader;

  final Future<String> Function(imglib.Image)? _variantCodeReader;
  final Future<(String, String)> Function(imglib.Image)? _identityReader;

  static const outputWidth = 1190;
  static const outputHeight = 1684;

  static String cleanStudentName(String raw) {
    var value = raw.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    value = value.replaceFirst(
      RegExp(
        r'^(?:(?:اسم\s*(?:الطالب|التلميذ))|(?:student\s*name)|(?:رقم\s*الجلوس)|(?:الجلوس))\s*[:：\-]?\s*',
        caseSensitive: false,
      ),
      '',
    );
    value = value
        .replaceAll(RegExp(r'[^ء-يA-Za-z\s]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return RegExp(r'[ء-يA-Za-z]').hasMatch(value) ? value : '';
  }

  static bool isLikelyStudentName(String value) {
    final cleaned = cleanStudentName(value);
    final letters = RegExp(r'[ء-يA-Za-z]').allMatches(cleaned).length;
    final words = cleaned.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
    if (letters < 4 || words.length < 2 || words.length > 6) return false;
    if (words.any((word) => word.length < 2)) return false;
    if (RegExp(r'(.)\1\1').hasMatch(cleaned)) return false;
    const forbidden = {'اسم', 'الطالب', 'التلميذ', 'رقم', 'الجلوس', 'student', 'name'};
    return !words.any((word) => forbidden.contains(word.toLowerCase()));
  }

  Future<List<ScanPoint>> detectCorners(Uint8List bytes) async {
    final pairs = await Isolate.run(() => _detectCornerCoordinates(bytes));
    return pairs.map((p) => ScanPoint(p[0], p[1])).toList(growable: false);
  }

  List<ScanPoint> _detectCornersSync(Uint8List bytes) {
    final decoded = imglib.decodeImage(bytes);
    if (decoded == null) throw StateError('تعذر قراءة الصورة.');

    final scale = decoded.width > 1200 ? 1200 / decoded.width : 1.0;
    final small = scale < 1
        ? imglib.copyResize(decoded, width: 1200)
        : decoded;
    final w = small.width;
    final h = small.height;
    final seen = Uint8List(w * h);
    final queue = <int>[];
    final candidates = <ScanPoint>[];

    // Find compact, nearly square dark components. The paper can occupy a
    // small or off-centre part of the camera frame, so marker search must not
    // assume fixed 15%/85% image coordinates.
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final start = y * w + x;
        if (seen[start] != 0) continue;
        final pixel = small.getPixel(x, y);
        final gray = 0.299 * pixel.r + 0.587 * pixel.g + 0.114 * pixel.b;
        if (gray > 90) {
          seen[start] = 1;
          continue;
        }

        queue
          ..clear()
          ..add(start);
        seen[start] = 1;
        var head = 0;
        var minX = x, maxX = x, minY = y, maxY = y;
        while (head < queue.length) {
          final index = queue[head++];
          final px = index % w;
          final py = index ~/ w;
          minX = math.min(minX, px);
          maxX = math.max(maxX, px);
          minY = math.min(minY, py);
          maxY = math.max(maxY, py);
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

        final bw = maxX - minX + 1;
        final bh = maxY - minY + 1;
        final ratio = bw / bh;
        final area = bw * bh;
        if (bw >= 5 && bh >= 5 &&
            bw <= w * 0.06 && bh <= w * 0.06 &&
            ratio >= 0.65 && ratio <= 1.55 &&
            area >= 20 && queue.length >= area * 0.35) {
          candidates.add(ScanPoint((minX + maxX) / 2, (minY + maxY) / 2));
        }
      }
    }

    if (candidates.length < 4) {
      throw StateError(
        'لم أتمكن من اكتشاف مربعات المعايرة الأربعة. قرّب الورقة، أظهر أطرافها كاملة، وتجنب الظلال القوية.',
      );
    }

    // Use broad image quadrants and select the best-positioned square in each.
    // This supports camera frames where the paper is centred with large
    // margins, unlike the former narrow fixed zones that rejected real photos.
    const targets = <(double, double)>[
      (0.25, 0.22), // top-left
      (0.75, 0.22), // top-right
      (0.75, 0.78), // bottom-right
      (0.25, 0.78), // bottom-left
    ];
    final selected = <ScanPoint>[];
    final used = <int>{};
    for (var corner = 0; corner < 4; corner++) {
      final target = targets[corner];
      var best = -1;
      var bestScore = double.infinity;
      for (var i = 0; i < candidates.length; i++) {
        if (used.contains(i)) continue;
        final point = candidates[i];
        final left = corner == 0 || corner == 3;
        final top = corner == 0 || corner == 1;
        if ((left && point.x >= w * 0.48) ||
            (!left && point.x <= w * 0.52) ||
            (top && point.y >= h * 0.48) ||
            (!top && point.y <= h * 0.52)) {
          continue;
        }
        final dx = (point.x / w - target.$1) / 0.5;
        final dy = (point.y / h - target.$2) / 0.5;
        final score = dx * dx + dy * dy;
        if (score < bestScore) {
          best = i;
          bestScore = score;
        }
      }
      if (best < 0 || bestScore > 1.0) {
        throw StateError(
          'تعذر تحديد مربع معايرة في أحد أركان الورقة. تأكد من ظهور الورقة كاملة وبالاتجاه الصحيح.',
        );
      }
      used.add(best);
      selected.add(ScanPoint(
        candidates[best].x / scale,
        candidates[best].y / scale,
      ));
    }

    return selected;
  }

  Future<OmrReadout> scan({
    required List<int> imageBytes,
    List<ScanPoint>? corners,
    required Exam exam,
    String? variantCodeOverride,
  }) async {
    final bytes = Uint8List.fromList(imageBytes);
    final source = imglib.decodeImage(bytes);
    if (source == null) throw StateError('تعذر قراءة الصورة.');
    final detected = corners ?? await detectCorners(bytes);
    if (detected.length != 4) throw ArgumentError('تعذر تحديد زوايا الورقة.');
    _validateCorners(detected, source.width, source.height);
    final coordinates = detected.map((p) => [p.x, p.y]).toList(growable: false);
    final warpedBytes = await Isolate.run(() => _warpPageInBackground(bytes, coordinates));
    final warped = imglib.decodeImage(warpedBytes);
    if (warped == null) throw StateError('تعذر تجهيز صورة الورقة بعد ضبط المنظور.');
    return _readWarped(warped, exam, variantCodeOverride: variantCodeOverride);
  }

  Future<OmrReadout> _readWarped(
    imglib.Image warped,
    Exam exam, {
    String? variantCodeOverride,
  }) async {
    final identity = await (_identityReader?.call(warped) ?? _readStudentIdentity(warped));
    var code = variantCodeOverride?.trim().toUpperCase();
    if (code == null || code.isEmpty) {
      code = await (_variantCodeReader?.call(warped) ?? _readVariantCode(warped));
    }

    ExamVariant? variant;
    if (code == 'BASE') {
      variant = null;
    } else if (exam.variants.isNotEmpty) {
      if (code.isEmpty) {
        throw StateError('تعذر قراءة كود النموذج؛ أعد التصوير أو أدخله يدوياً. لم يتم اعتماد أي درجة.');
      }
      for (final candidate in exam.variants) {
        if (candidate.code == code) variant = candidate;
      }
      if (variant == null && code.length > 1) {
        final shortened = code.substring(0, code.length - 1);
        for (final candidate in exam.variants) {
          if (candidate.code == shortened) variant = candidate;
        }
      }
      if (variant == null) {
        throw StateError('كود النموذج غير مسجل في هذا الاختبار: $code. لم يتم اعتماد الدرجة.');
      }
      code = variant.code;
    } else if (code.isNotEmpty) {
      throw StateError('كود الورقة لا يطابق الاختبار المحدد. لم يتم اعتماد الدرجة.');
    } else {
      code = 'BASE';
    }

    final layout = variant == null
        ? exam
        : Exam(
            id: exam.id,
            title: exam.title,
            subject: exam.subject,
            questionCount: exam.questionCount,
            optionCount: exam.optionCount,
            answerKey: exam.answerKey,
            questionTypes: variant.questionOrder.map((q) => exam.questionTypes[q]).toList(),
          );
    final normalized = await Isolate.run(() =>
        _normalizeEncodedPageInBackground(Uint8List.fromList(imglib.encodeJpg(warped, quality: 90))));
    final displayedAnswers = <int?>[];
    final ambiguous = <int>[];
    final blanks = <int>[];
    final markedForReview = <List<int>>[];

    for (var q = 0; q < layout.questionCount; q++) {
      final scores = <double>[];
      for (var option = 0; option < layout.optionsFor(q); option++) {
        final point = OmrSheetService.positionFor(layout, q, option);
        scores.add(_darkRatio(
          normalized,
          warped.width,
          warped.height,
          (point.x * outputWidth).round(),
          (point.y * outputHeight).round(),
        ));
      }
      final ranked = List<int>.generate(scores.length, (i) => i)
        ..sort((a, b) => scores[b].compareTo(scores[a]));
      // A photographed pencil/blue-black mark can be lighter than a scanned
      // black fill. Keep a distinction between blank, weak and selected bubbles,
      // while tolerating marks that do not cover the exact centre.
      const weakThreshold = 0.10;
      const filledThreshold = 0.28;
      const minimumWinner = 0.34;
      const winnerGap = 0.09;
      final filled = <int>[
        for (var i = 0; i < scores.length; i++)
          if (scores[i] >= filledThreshold) i,
      ];
      final possible = <int>[
        for (var i = 0; i < scores.length; i++)
          if (scores[i] >= weakThreshold) i,
      ];
      markedForReview.add(filled);
      final best = scores[ranked.first];
      final second = ranked.length > 1 ? scores[ranked[1]] : 0.0;
      if (possible.isEmpty) {
        displayedAnswers.add(null);
        blanks.add(OmrSheetService.visualQuestionNumber(layout, q));
      } else if (filled.length != 1 || possible.length != 1 ||
          best < minimumWinner || best - second < winnerGap) {
        displayedAnswers.add(null);
        ambiguous.add(OmrSheetService.visualQuestionNumber(layout, q));
      } else {
        displayedAnswers.add(ranked.first);
      }
    }

    final answers = variant == null
        ? displayedAnswers
        : variant.mapDisplayedAnswersToOriginal(displayedAnswers);
    final questionNumbers = List<int>.generate(
      exam.questionCount,
      (q) => variant == null
          ? OmrSheetService.visualQuestionNumber(exam, q)
          : variant.questionOrder.indexOf(q) + 1,
    );
    final optionDisplayIndex = List<List<int>>.generate(exam.questionCount, (q) {
      final count = exam.optionsFor(q);
      if (variant == null) return List<int>.generate(count, (i) => i);
      return List<int>.generate(count, (i) => variant!.optionOrder[q].indexOf(i));
    });

    return OmrReadout(
      answers: answers,
      ambiguousQuestions: ambiguous,
      blankQuestions: blanks,
      studentName: identity.$1,
      seatNumber: identity.$2,
      variantCode: code,
      questionNumbers: questionNumbers,
      optionDisplayIndex: optionDisplayIndex,
      questionOrder: variant == null
          ? List<int>.generate(exam.questionCount, (q) => q)
          : List<int>.from(variant.questionOrder),
      variantAnswerKey: variant == null
          ? List<int?>.from(exam.answerKey)
          : variant.getAnswerKey(exam.answerKey),
      warpedImageBytes: Uint8List.fromList(imglib.encodeJpg(warped, quality: 92)),
      displayedMarkedOptions: markedForReview,
    );
  }

  Future<String> _readVariantCode(imglib.Image warped) async {
    // Read a generous footer crop: the OCR must see the complete printed code,
    // while still excluding nearby bubble rows and page-edge background.
    const left = 20, top = 1510, width = 660, height = 150;
    if (warped.width < left + width || warped.height < top + height) return '';
    final crop = imglib.grayscale(imglib.copyCrop(
      warped,
      x: left,
      y: top,
      width: width,
      height: height,
    ));
    imglib.contrast(crop, contrast: 155);
    final enlarged = imglib.copyResize(crop, width: width * 3, height: height * 3);
    final dir = await Directory.systemTemp.createTemp('alqadi_variant_');
    final file = File('${dir.path}/variant.png');
    try {
      await file.writeAsBytes(imglib.encodePng(enlarged), flush: true);
      for (final mode in ['7', '6', '11']) {
        final raw = await TesseractOcr.extractText(
          file.path,
          config: OCRConfig(
            language: 'eng',
            engine: OCREngine.tesseract,
            options: {
              'tessedit_pageseg_mode': mode,
              'tessedit_char_whitelist': 'QABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-:',
            },
          ),
        );
        final text = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9-]'), '');
        if (text.contains('BASE')) return 'BASE';
        final match = RegExp(r'Q[A-Z0-9]{4}-[0-9]{2,3}').firstMatch(text);
        if (match != null) return match.group(0)!;
      }
      return '';
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  Future<(String, String)> _readStudentIdentity(imglib.Image warped) async {
    Future<String> recognize({
      required int left,
      required int top,
      required int width,
      required int height,
      required String language,
      required String filename,
    }) async {
      if (warped.width < left + width) return '';
      final crop = imglib.grayscale(imglib.copyCrop(
        warped,
        x: left,
        y: top.clamp(0, warped.height - height).toInt(),
        width: width,
        height: height,
      ));
      imglib.contrast(crop, contrast: 145);
      final enlarged = imglib.copyResize(crop, width: width * 3, height: height * 3);
      final dir = await Directory.systemTemp.createTemp('alqadi_identity_');
      final file = File('${dir.path}/$filename.png');
      try {
        await file.writeAsBytes(imglib.encodePng(enlarged), flush: true);
        return TesseractOcr.extractText(
          file.path,
          config: OCRConfig(
            language: language,
            engine: OCREngine.tesseract,
            options: {'tessedit_pageseg_mode': '7', 'user_defined_dpi': '240'},
          ),
        );
      } finally {
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    }

    try {
      final rawName = await recognize(
        left: 65,
        top: 350,
        width: 1060,
        height: 90,
        language: 'ara+eng',
        filename: 'student-name',
      );
      final cleaned = cleanStudentName(rawName);
      final rawSeat = await recognize(
        left: 606,
        top: 334,
        width: 528,
        height: 52,
        language: 'ara+eng',
        filename: 'seat-number',
      );
      final digits = rawSeat
          .replaceAll('٠', '0').replaceAll('١', '1').replaceAll('٢', '2')
          .replaceAll('٣', '3').replaceAll('٤', '4').replaceAll('٥', '5')
          .replaceAll('٦', '6').replaceAll('٧', '7').replaceAll('٨', '8')
          .replaceAll('٩', '9');
      return (
        isLikelyStudentName(cleaned) ? cleaned : '',
        RegExp(r'\d+').firstMatch(digits)?.group(0) ?? '',
      );
    } catch (_) {
      return ('', '');
    }
  }

  imglib.Image _warp(imglib.Image source, List<ScanPoint> corners) {
    // The detected coordinates are centers of the printed 14-point markers.
    const destinations = <ScanPoint>[
      ScanPoint(22, 24),
      ScanPoint(573, 24),
      ScanPoint(573, 803),
      ScanPoint(22, 803),
    ];
    final from = destinations
        .map((p) => ScanPoint(
              p.x / OmrSheetService.pageWidth * outputWidth,
              p.y / OmrSheetService.pageHeight * outputHeight,
            ))
        .toList(growable: false);
    final h = _homography(from, corners);
    final out = imglib.Image(width: outputWidth, height: outputHeight, numChannels: 3);
    for (var y = 0; y < outputHeight; y++) {
      for (var x = 0; x < outputWidth; x++) {
        final den = h[6] * x + h[7] * y + 1;
        if (den.abs() < 1e-10) {
          out.setPixelRgb(x, y, 255, 255, 255);
          continue;
        }
        final sx = (h[0] * x + h[1] * y + h[2]) / den;
        final sy = (h[3] * x + h[4] * y + h[5]) / den;
        if (sx >= 0 && sy >= 0 && sx < source.width - 1 && sy < source.height - 1) {
          final pixel = source.getPixel(sx.round(), sy.round());
          out.setPixelRgb(x, y, pixel.r.toInt(), pixel.g.toInt(), pixel.b.toInt());
        } else {
          out.setPixelRgb(x, y, 255, 255, 255);
        }
      }
    }
    return out;
  }

  void _validateCorners(List<ScanPoint> points, int width, int height) {
    for (final p in points) {
      if (!p.x.isFinite || !p.y.isFinite || p.x < 0 || p.y < 0 || p.x >= width || p.y >= height) {
        throw ArgumentError('إحدى الزوايا خارج حدود الصورة.');
      }
    }
    var sign = 0;
    var twiceArea = 0.0;
    for (var i = 0; i < 4; i++) {
      final a = points[i], b = points[(i + 1) % 4], c = points[(i + 2) % 4];
      final cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
      if (cross.abs() < 1) throw ArgumentError('زوايا الورقة متقاربة أو على خط واحد.');
      final current = cross > 0 ? 1 : -1;
      if (sign != 0 && current != sign) {
        throw ArgumentError('ترتيب الزوايا غير صحيح؛ ابدأ أعلى اليسار ثم مع عقارب الساعة.');
      }
      sign = current;
      twiceArea += a.x * b.y - b.x * a.y;
    }
    if (twiceArea.abs() < 2000) throw ArgumentError('المساحة المحددة صغيرة جداً.');
  }

  List<double> _homography(List<ScanPoint> from, List<ScanPoint> to) {
    final matrix = <List<double>>[];
    for (var i = 0; i < 4; i++) {
      final x = from[i].x, y = from[i].y, u = to[i].x, v = to[i].y;
      matrix.add([x, y, 1, 0, 0, 0, -u * x, -u * y, u]);
      matrix.add([0, 0, 0, x, y, 1, -v * x, -v * y, v]);
    }
    for (var col = 0; col < 8; col++) {
      var pivot = col;
      for (var row = col + 1; row < 8; row++) {
        if (matrix[row][col].abs() > matrix[pivot][col].abs()) pivot = row;
      }
      final swap = matrix[col];
      matrix[col] = matrix[pivot];
      matrix[pivot] = swap;
      final divisor = matrix[col][col];
      if (divisor.abs() < 1e-10) throw StateError('تعذر ضبط منظور الصورة.');
      for (var j = col; j < 9; j++) matrix[col][j] /= divisor;
      for (var row = 0; row < 8; row++) {
        if (row == col) continue;
        final factor = matrix[row][col];
        for (var j = col; j < 9; j++) matrix[row][j] -= factor * matrix[col][j];
      }
    }
    return List<double>.generate(8, (i) => matrix[i][8]);
  }

  Uint8List _normalizeForLighting(imglib.Image image) {
    final width = image.width, height = image.height, stride = image.width + 1;
    final integral = Int64List((width + 1) * (height + 1));
    final gray = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      var rowSum = 0;
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, y);
        final value = (0.299 * p.r + 0.587 * p.g + 0.114 * p.b).round().clamp(0, 255);
        gray[y * width + x] = value;
        rowSum += value;
        integral[(y + 1) * stride + x + 1] = integral[y * stride + x + 1] + rowSum;
      }
    }
    const radius = 20;
    final normalized = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final y0 = (y - radius).clamp(0, height - 1);
      final y1 = (y + radius + 1).clamp(0, height);
      for (var x = 0; x < width; x++) {
        final x0 = (x - radius).clamp(0, width - 1);
        final x1 = (x + radius + 1).clamp(0, width);
        final sum = integral[y1 * stride + x1] - integral[y0 * stride + x1] -
            integral[y1 * stride + x0] + integral[y0 * stride + x0];
        final area = (x1 - x0) * (y1 - y0);
        final background = area == 0 ? 255.0 : sum / area;
        normalized[y * width + x] =
            (gray[y * width + x] * 255 / math.max(1, background)).round().clamp(0, 255);
      }
    }
    return normalized;
  }

  double _darkRatio(Uint8List gray, int width, int height, int cx, int cy) {
    // The printed bubble outline is outside this inner disk. A 7 px radius
    // samples more of the filled area and tolerates small alignment errors.
    const radius = 7;
    const darkCutoff = 185;
    var dark = 0, total = 0;
    for (var y = -radius; y <= radius; y++) {
      for (var x = -radius; x <= radius; x++) {
        if (x * x + y * y > radius * radius) continue;
        final px = cx + x, py = cy + y;
        if (px < 0 || py < 0 || px >= width || py >= height) continue;
        if (gray[py * width + px] < darkCutoff) dark++;
        total++;
      }
    }
    return total == 0 ? 0 : dark / total;
  }
}

List<List<double>> _detectCornerCoordinates(Uint8List bytes) =>
    OmrScannerService()
        ._detectCornersSync(bytes)
        .map((p) => <double>[p.x, p.y])
        .toList(growable: false);

Uint8List _warpPageInBackground(Uint8List bytes, List<List<double>> points) {
  var source = imglib.decodeImage(bytes);
  if (source == null) throw StateError('تعذر قراءة الصورة.');
  var corners = points.map((p) => ScanPoint(p[0], p[1])).toList(growable: false);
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
