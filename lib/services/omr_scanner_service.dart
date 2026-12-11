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
    this.displayedAnswers = const [],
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
  /// Answers exactly as read on the printed sheet, before variant remapping.
  final List<int?> displayedAnswers;
  /// Score is always calculated against the answer key in the same displayed order.
  int get correctCount => List<int>.generate(displayedAnswers.length, (q) => q)
      .where((q) => q < variantAnswerKey.length && displayedAnswers[q] != null &&
          displayedAnswers[q] == variantAnswerKey[q]).length;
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

    // Keep component detection at a predictable size while using separate X/Y
    // scale factors. Camera photos can be portrait, landscape or EXIF-rotated.
    final scale = math.min(1.0, 1200 / decoded.width);
    final small = scale < 1 ? imglib.copyResize(decoded, width: 1200) : decoded;
    final w = small.width, h = small.height;
    final seen = Uint8List(w * h);
    final queue = <int>[];
    final candidates = <_CornerCandidate>[];

    // Detect markers by contrast against their LOCAL paper, not an absolute
    // gray cutoff. This keeps pale markers visible under uneven exposure.
    final luma = Float64List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        luma[y * w + x] = _gray(small, x, y);
      }
    }
    final localPaper = _boxBlur(luma, w, h, math.max(8, (w * .045).round()));

    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final start = y * w + x;
        if (seen[start] != 0) continue;
        if (_relativeDarkness(luma[start], localPaper[start]) < .26) {
          seen[start] = 1;
          continue;
        }
        queue..clear()..add(start);
        seen[start] = 1;
        var head = 0, minX = x, maxX = x, minY = y, maxY = y;
        while (head < queue.length) {
          final index = queue[head++], px = index % w, py = index ~/ w;
          minX = math.min(minX, px); maxX = math.max(maxX, px);
          minY = math.min(minY, py); maxY = math.max(maxY, py);
          for (var dy = -1; dy <= 1; dy++) {
            for (var dx = -1; dx <= 1; dx++) {
              final nx = px + dx, ny = py + dy;
              if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
              final ni = ny * w + nx;
              if (seen[ni] != 0) continue;
              seen[ni] = 1;
              if (_relativeDarkness(luma[ni], localPaper[ni]) >= .26) queue.add(ni);
            }
          }
        }
        final bw = maxX - minX + 1, bh = maxY - minY + 1;
        final ratio = bw / bh;
        final area = bw * bh;
        final fill = queue.length / area;
        if (bw >= 5 && bh >= 5 && bw <= w * .035 && bh <= w * .035 &&
            ratio >= .72 && ratio <= 1.38 && fill >= .82 && queue.length >= 18) {
          final point = ScanPoint((minX + maxX) / 2, (minY + maxY) / 2);
          final side = (bw + bh) / 2;
          // The printed calibration marker is square, solid and has paper
          // immediately inward. This rejects dark carpet motifs and text.
          final paperScore = _paperOnInside(small, point, side, w, h);
          candidates.add(_CornerCandidate(point, side, fill, paperScore));
        }
      }
    }

    if (candidates.length < 4) {
      throw StateError('لم أتمكن من تمييز مربعات المعايرة. قرّب الورقة وأظهر زواياها الأربع بوضوح.');
    }

    // Limit clutter before evaluating combinations. Candidate ranking favours
    // compact, solid squares with bright paper on the inward-facing side.
    candidates.sort((a, b) => b.localScore.compareTo(a.localScore));
    final pool = candidates.take(80).toList(growable: false);
    List<ScanPoint>? bestQuad;
    var bestScore = double.infinity;
    // Corner zones are relative to the frame centre, not fixed 15/85% bands.
    // Evaluate combinations because patterned backgrounds can contain many
    // small dark components; the right choice is the set forming a page quad.
    final tl = pool.where((c) => c.point.x < w * .52 && c.point.y < h * .52).toList();
    final tr = pool.where((c) => c.point.x > w * .48 && c.point.y < h * .52).toList();
    final br = pool.where((c) => c.point.x > w * .48 && c.point.y > h * .48).toList();
    final bl = pool.where((c) => c.point.x < w * .52 && c.point.y > h * .48).toList();

    for (final a in tl) {
      for (final b in tr) {
        if (_distance(a.point, b.point) < w * .15) continue;
        for (final c in br) {
          if (_distance(b.point, c.point) < h * .15) continue;
          for (final d in bl) {
            if (_distance(c.point, d.point) < w * .15 ||
                _distance(d.point, a.point) < h * .15) continue;
            if (identical(a, b) || identical(a, c) || identical(a, d) ||
                identical(b, c) || identical(b, d) || identical(c, d)) continue;
            final score = _quadScore(a, b, c, d, w, h);
            if (score < bestScore) {
              bestScore = score;
              bestQuad = [a.point, b.point, c.point, d.point];
            }
          }
        }
      }
    }

    if (bestQuad == null || bestScore > 2.4) {
      throw StateError('تعذر ترتيب مربعات المعايرة الأربعة. أعد التصوير مع ظهور الورقة كاملة ومن أعلى.');
    }
    return bestQuad
        .map((p) => ScanPoint(p.x / scale, p.y / scale))
        .toList(growable: false);
  }

  double _relativeDarkness(double pixel, double paper) {
    if (paper < 35) return 0;
    return ((paper - pixel) / paper).clamp(0.0, 1.0);
  }

  /// Local mean illumination using an integral image (O(width * height)).
  /// A broad window estimates the paper level around each printed marker.
  Float64List _boxBlur(Float64List source, int width, int height, int radius) {
    final stride = width + 1;
    final integral = Float64List((width + 1) * (height + 1));
    for (var y = 0; y < height; y++) {
      var rowSum = 0.0;
      for (var x = 0; x < width; x++) {
        rowSum += source[y * width + x];
        integral[(y + 1) * stride + x + 1] =
            integral[y * stride + x + 1] + rowSum;
      }
    }
    final result = Float64List(width * height);
    for (var y = 0; y < height; y++) {
      final y0 = math.max(0, y - radius), y1 = math.min(height - 1, y + radius);
      for (var x = 0; x < width; x++) {
        final x0 = math.max(0, x - radius), x1 = math.min(width - 1, x + radius);
        final sum = integral[(y1 + 1) * stride + x1 + 1]
            - integral[y0 * stride + x1 + 1]
            - integral[(y1 + 1) * stride + x0]
            + integral[y0 * stride + x0];
        result[y * width + x] =
            sum / ((x1 - x0 + 1) * (y1 - y0 + 1));
      }
    }
    return result;
  }

  double _gray(imglib.Image image, int x, int y) {
    final p = image.getPixel(x, y);
    return .299 * p.r + .587 * p.g + .114 * p.b;
  }

  double _paperOnInside(imglib.Image image, ScanPoint p, double side, int w, int h) {
    // Marker interior is directed approximately toward the image centre.
    // A 5x5 sample beyond the square should be paper, not the patterned surface.
    final vx = w / 2 - p.x, vy = h / 2 - p.y;
    final length = math.sqrt(vx * vx + vy * vy);
    if (length == 0) return 0;
    final cx = (p.x + vx / length * side * 1.4).round();
    final cy = (p.y + vy / length * side * 1.4).round();
    var sum = 0, n = 0;
    for (var dy = -2; dy <= 2; dy++) {
      for (var dx = -2; dx <= 2; dx++) {
        final x = cx + dx, y = cy + dy;
        if (x < 0 || y < 0 || x >= w || y >= h) continue;
        sum += _gray(image, x, y).round();
        n++;
      }
    }
    final mean = n == 0 ? 0.0 : sum / n;
    return (mean - 85).clamp(0, 150) / 150;
  }

  double _distance(ScanPoint a, ScanPoint b) =>
      math.sqrt(math.pow(a.x - b.x, 2) + math.pow(a.y - b.y, 2));

  double _quadScore(_CornerCandidate tl, _CornerCandidate tr,
      _CornerCandidate br, _CornerCandidate bl, int w, int h) {
    final top = _distance(tl.point, tr.point);
    final bottom = _distance(bl.point, br.point);
    final left = _distance(tl.point, bl.point);
    final right = _distance(tr.point, br.point);
    if (top < w * .18 || bottom < w * .18 || left < h * .12 || right < h * .12) {
      return double.infinity;
    }
    final width = (top + bottom) / 2;
    final height = (left + right) / 2;
    final aspect = height / width;
    // The marker-centre rectangle on A4 is about 1.41 tall/wide. Allow strong
    // perspective but rule out accidental groups from the background.
    if (aspect < .55 || aspect > 2.8) return double.infinity;
    final topParallel = _directionDifference(tl.point, tr.point, bl.point, br.point);
    final sideParallel = _directionDifference(tl.point, bl.point, tr.point, br.point);
    final diagonalMismatch = _distance(tl.point, br.point) - _distance(tr.point, bl.point);
    final centerError = diagonalMismatch.abs() / math.max(width, height);
    final sizeMean = (tl.side + tr.side + br.side + bl.side) / 4;
    final sizeError = [tl.side, tr.side, br.side, bl.side]
        .map((s) => (s - sizeMean).abs() / math.max(1, sizeMean))
        .reduce((a, b) => a + b) / 4;
    final paperPenalty = 1 - (tl.paperScore + tr.paperScore + br.paperScore + bl.paperScore) / 4;
    final fillPenalty = 1 - (tl.fill + tr.fill + br.fill + bl.fill) / 4;
    // Prefer a large, page-shaped quadrilateral; the small area reward avoids
    // selecting four nearby textile motifs when actual page markers exist.
    final area = (top + bottom) * (left + right) / 4;
    final areaReward = 1 / math.sqrt(math.max(1, area));
    return topParallel + sideParallel + centerError * 2 + sizeError +
        paperPenalty * .9 + fillPenalty * .35 + areaReward * 18;
  }

  double _directionDifference(ScanPoint a1, ScanPoint a2, ScanPoint b1, ScanPoint b2) {
    final ax = a2.x - a1.x, ay = a2.y - a1.y;
    final bx = b2.x - b1.x, by = b2.y - b1.y;
    final al = math.sqrt(ax * ax + ay * ay), bl = math.sqrt(bx * bx + by * by);
    if (al == 0 || bl == 0) return 1;
    final cross = (ax * by - ay * bx).abs() / (al * bl);
    return cross;
  }

  Future<OmrReadout> scan({
    required List<int> imageBytes,
    List<ScanPoint>? corners,
    required Exam exam,
    String? variantCodeOverride,
  }) async {
    if (!exam.hasAnswerKey) {
      throw StateError('مفتاح الإجابة غير مكتمل أو غير محفوظ لهذا الاختبار. لا يمكن تصحيح الورقة بأمان.');
    }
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

  Future<OmrReadout> _readWarped(imglib.Image warped, Exam exam,
      {String? variantCodeOverride}) async {
    // Name OCR and model-code OCR read separate printed regions; run them
    // concurrently so the slower OCR task does not block the other.
    final identityFuture = _identityReader?.call(warped) ?? _readStudentIdentity(warped);
    final allowedCodes = exam.variants.map((v) => v.code).toList(growable: false);
    final codeFuture = variantCodeOverride?.trim().isNotEmpty == true
        ? Future<String>.value(variantCodeOverride!.trim().toUpperCase())
        : (_variantCodeReader?.call(warped) ??
            _readVariantCode(warped, allowedCodes: allowedCodes));
    final identity = await identityFuture;
    var code = await codeFuture;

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
      if (variant == null && code != null && code.length > 1) {
        // Some OCR engines append one stray final digit. Remove it only when
        // the remaining code is an exact, unique registered model code.
        final trimmed = code.substring(0, code.length - 1);
        final exact = exam.variants.where((v) => v.code == trimmed).toList();
        if (exact.length == 1) variant = exact.single;
      }
      if (variant == null) {
        throw StateError('كود النموذج غير مؤكد أو غير مطابق لنموذج مسجل: $code. لم يتم اعتماد الدرجة حفاظاً على صحة التصحيح.');
      }
      code = variant.code;
    } else if (code.isNotEmpty && code != 'BASE') {
      throw StateError('كود الورقة لا يطابق الاختبار المحدد. لم يتم اعتماد الدرجة.');
    } else {
      code = 'BASE';
    }

    final layout = variant == null ? exam : Exam(
      id: exam.id,
      title: exam.title,
      subject: exam.subject,
      questionCount: exam.questionCount,
      optionCount: exam.optionCount,
      answerKey: exam.answerKey,
      questionTypes: variant.questionOrder.map((q) => exam.questionTypes[q]).toList(),
    );
    final normalized = await Isolate.run(() => _normalizeEncodedPageInBackground(
        Uint8List.fromList(imglib.encodeJpg(warped, quality: 90))));
    final displayedAnswers = <int?>[], ambiguous = <int>[], blanks = <int>[];
    final markedForReview = <List<int>>[];
    for (var q = 0; q < layout.questionCount; q++) {
      final scores = <double>[];
      for (var option = 0; option < layout.optionsFor(q); option++) {
        final p = OmrSheetService.positionFor(layout, q, option);
        scores.add(_darkRatio(normalized, warped.width, warped.height,
            (p.x * outputWidth).round(), (p.y * outputHeight).round()));
      }
      final ranked = List<int>.generate(scores.length, (i) => i)
        ..sort((a, b) => scores[b].compareTo(scores[a]));
      const weakThreshold = .10, filledThreshold = .28;
      const minimumWinner = .34, winnerGap = .09;
      final filled = <int>[for (var i = 0; i < scores.length; i++) if (scores[i] >= filledThreshold) i];
      final possible = <int>[for (var i = 0; i < scores.length; i++) if (scores[i] >= weakThreshold) i];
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

    final answers = variant == null ? displayedAnswers : variant.mapDisplayedAnswersToOriginal(displayedAnswers);
    final questionNumbers = List<int>.generate(exam.questionCount, (q) => variant == null
        ? OmrSheetService.visualQuestionNumber(exam, q)
        : variant.questionOrder.indexOf(q) + 1);
    final optionDisplayIndex = List<List<int>>.generate(exam.questionCount, (q) {
      final count = exam.optionsFor(q);
      return variant == null
          ? List<int>.generate(count, (i) => i)
          : List<int>.generate(count, (i) => variant!.optionOrder[q].indexOf(i));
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
      displayedAnswers: List<int?>.from(displayedAnswers),
      warpedImageBytes: Uint8List.fromList(imglib.encodeJpg(warped, quality: 92)),
      displayedMarkedOptions: markedForReview,
    );
  }

  Future<String> _readVariantCode(imglib.Image warped, {List<String> allowedCodes = const []}) async {
    // First try one OCR pass per independent region. A result is accepted only
    // when BOTH printed copies independently match the same registered code.
    // Any uncertainty falls back to the original three-mode voting path.
    final regions = <(int, int, int, int)>[
      (800, 330, 380, 130),
      (20, 1500, 660, 165),
    ];
    final dir = await Directory.systemTemp.createTemp('alqadi_variant_');
    try {
      final preparedFiles = <File>[];
      for (var regionIndex = 0; regionIndex < regions.length; regionIndex++) {
        final (left, top, width, height) = regions[regionIndex];
        if (warped.width < left + width || warped.height < top + height) return '';
        final crop = imglib.grayscale(imglib.copyCrop(warped,
            x: left, y: top, width: width, height: height));
        final processed = imglib.copyResize(crop,
            width: crop.width * 4, height: crop.height * 4);
        imglib.contrast(processed, contrast: 170);
        final file = File('${dir.path}/code_$regionIndex.png');
        await file.writeAsBytes(imglib.encodePng(processed), flush: true);
        preparedFiles.add(file);
      }

      final quickCodes = <String>[];
      for (final file in preparedFiles) {
        final raw = await TesseractOcr.extractText(file.path, config: OCRConfig(
          language: 'eng', engine: OCREngine.tesseract,
          options: {
            'tessedit_pageseg_mode': '7',
            'tessedit_char_whitelist': 'QABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-:',
          },
        ));
        final upper = raw.toUpperCase();
        if (upper.contains('BASE') || upper.contains('BA5E')) {
          quickCodes.add('BASE');
          continue;
        }
        final normalized = _normalizeCodeText(raw);
        final match = RegExp(r'Q[A-Z0-9]{4}[0-9]{2,3}').firstMatch(normalized);
        if (match == null) {
          quickCodes.add('');
          continue;
        }
        final found = _restoreCodeDash(match.group(0)!);
        quickCodes.add(allowedCodes.isEmpty || allowedCodes.contains(found) ? found : '');
      }
      if (quickCodes.length == 2 && quickCodes[0].isNotEmpty &&
          quickCodes[0] == quickCodes[1]) {
        return quickCodes[0];
      }

      // Conservative fallback: preserve the established multi-mode consensus.
      final regionCodes = <String>[];
      for (var regionIndex = 0; regionIndex < regions.length; regionIndex++) {
        final file = preparedFiles[regionIndex];
        final votes = <String, int>{};
        for (final mode in ['7', '6', '11']) {
          final raw = await TesseractOcr.extractText(file.path, config: OCRConfig(
            language: 'eng', engine: OCREngine.tesseract,
            options: {
              'tessedit_pageseg_mode': mode,
              'tessedit_char_whitelist': 'QABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-:',
            },
          ));
          final upper = raw.toUpperCase();
          if (upper.contains('BASE') || upper.contains('BA5E')) {
            votes['BASE'] = (votes['BASE'] ?? 0) + 1;
            continue;
          }
          final normalized = _normalizeCodeText(raw);
          final match = RegExp(r'Q[A-Z0-9]{4}[0-9]{2,3}').firstMatch(normalized);
          if (match != null) {
            final found = _restoreCodeDash(match.group(0)!);
            if (allowedCodes.isEmpty || allowedCodes.contains(found)) {
              votes[found] = (votes[found] ?? 0) + 1;
            }
          }
        }
        if (votes.isEmpty) return '';
        final ranked = votes.entries.toList()
          ..sort((a, b) => b.value.compareTo(a.value));
        if (ranked.first.value < 2 ||
            (ranked.length > 1 && ranked[0].value == ranked[1].value)) {
          return '';
        }
        regionCodes.add(ranked.first.key);
      }
      return regionCodes.length == 2 && regionCodes[0] == regionCodes[1]
          ? regionCodes[0]
          : '';
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }

  String _normalizeCodeText(String raw) => raw.toUpperCase()
      .replaceAll('O', '0')
      .replaceAll('I', '1')
      .replaceAll('L', '1')
      .replaceAll('S', '5')
      .replaceAll('Z', '2')
      .replaceAll(RegExp(r'[^A-Z0-9]'), '');

  String _restoreCodeDash(String compact) {
    final dash = compact.indexOf('Q') + 5;
    return '${compact.substring(0, dash)}-${compact.substring(dash)}';
  }

  Future<(String, String)> _readStudentIdentity(imglib.Image warped) async {
    Future<String> recognize(int left, int top, int width, int height, String language, String name) async {
      if (warped.width < left + width) return '';
      final crop = imglib.grayscale(imglib.copyCrop(warped, x: left,
          y: top.clamp(0, warped.height - height).toInt(), width: width, height: height));
      imglib.contrast(crop, contrast: 145);
      final enlarged = imglib.copyResize(crop, width: width * 3, height: height * 3);
      final dir = await Directory.systemTemp.createTemp('alqadi_identity_');
      final file = File('${dir.path}/$name.png');
      try {
        await file.writeAsBytes(imglib.encodePng(enlarged), flush: true);
        return TesseractOcr.extractText(file.path, config: OCRConfig(
          language: language, engine: OCREngine.tesseract,
          options: {'tessedit_pageseg_mode': '7', 'user_defined_dpi': '240'},
        ));
      } finally { if (await dir.exists()) await dir.delete(recursive: true); }
    }
    try {
      // The new printed name box occupies the left side of the top row. Do
      // not include the adjacent model-code box in the name OCR crop.
      final rawName = await recognize(55, 345, 770, 105, 'ara+eng', 'student-name');
      final name = cleanStudentName(rawName);
      return (isLikelyStudentName(name) ? name : '', '');
    } catch (_) { return ('', ''); }
  }

  imglib.Image _warp(imglib.Image source, List<ScanPoint> corners) {
    const markerCenters = <ScanPoint>[ScanPoint(22, 24), ScanPoint(573, 24), ScanPoint(573, 803), ScanPoint(22, 803)];
    final outputPoints = markerCenters.map((p) => ScanPoint(
        p.x / OmrSheetService.pageWidth * outputWidth,
        p.y / OmrSheetService.pageHeight * outputHeight)).toList(growable: false);
    final h = _homography(outputPoints, corners);
    final out = imglib.Image(width: outputWidth, height: outputHeight, numChannels: 3);
    for (var y = 0; y < outputHeight; y++) {
      for (var x = 0; x < outputWidth; x++) {
        final den = h[6] * x + h[7] * y + 1;
        if (den.abs() < 1e-10) { out.setPixelRgb(x, y, 255, 255, 255); continue; }
        final sx = (h[0] * x + h[1] * y + h[2]) / den;
        final sy = (h[3] * x + h[4] * y + h[5]) / den;
        if (sx >= 0 && sy >= 0 && sx < source.width - 1 && sy < source.height - 1) {
          final p = source.getPixel(sx.round(), sy.round());
          out.setPixelRgb(x, y, p.r.toInt(), p.g.toInt(), p.b.toInt());
        } else { out.setPixelRgb(x, y, 255, 255, 255); }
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
    var sign = 0, twiceArea = 0.0;
    for (var i = 0; i < 4; i++) {
      final a = points[i], b = points[(i + 1) % 4], c = points[(i + 2) % 4];
      final cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x);
      if (cross.abs() < 1) throw ArgumentError('زوايا الورقة متقاربة أو على خط واحد.');
      final current = cross > 0 ? 1 : -1;
      if (sign != 0 && current != sign) throw ArgumentError('ترتيب الزوايا غير صحيح؛ ابدأ أعلى اليسار ثم مع عقارب الساعة.');
      sign = current;
      twiceArea += a.x * b.y - b.x * a.y;
    }
    if (twiceArea.abs() < 2000) throw ArgumentError('المساحة المحددة صغيرة جداً.');
  }

  List<double> _homography(List<ScanPoint> from, List<ScanPoint> to) {
    final m = <List<double>>[];
    for (var i = 0; i < 4; i++) {
      final x = from[i].x, y = from[i].y, u = to[i].x, v = to[i].y;
      m.add([x, y, 1, 0, 0, 0, -u*x, -u*y, u]);
      m.add([0, 0, 0, x, y, 1, -v*x, -v*y, v]);
    }
    for (var col = 0; col < 8; col++) {
      var pivot = col;
      for (var row = col + 1; row < 8; row++) if (m[row][col].abs() > m[pivot][col].abs()) pivot = row;
      final tmp = m[col]; m[col] = m[pivot]; m[pivot] = tmp;
      final divisor = m[col][col];
      if (divisor.abs() < 1e-10) throw StateError('تعذر ضبط منظور الصورة.');
      for (var j = col; j < 9; j++) m[col][j] /= divisor;
      for (var row = 0; row < 8; row++) {
        if (row == col) continue;
        final factor = m[row][col];
        for (var j = col; j < 9; j++) m[row][j] -= factor * m[col][j];
      }
    }
    return List<double>.generate(8, (i) => m[i][8]);
  }

  Uint8List _normalizeForLighting(imglib.Image image) {
    final width = image.width, height = image.height, stride = image.width + 1;
    final integral = Int64List((width + 1) * (height + 1));
    final gray = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      var rowSum = 0;
      for (var x = 0; x < width; x++) {
        final p = image.getPixel(x, y);
        final value = (.299*p.r + .587*p.g + .114*p.b).round().clamp(0, 255);
        gray[y*width+x] = value;
        rowSum += value;
        integral[(y+1)*stride+x+1] = integral[y*stride+x+1] + rowSum;
      }
    }
    const radius = 20;
    final normalized = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final y0 = (y-radius).clamp(0, height-1), y1 = (y+radius+1).clamp(0, height);
      for (var x = 0; x < width; x++) {
        final x0 = (x-radius).clamp(0, width-1), x1 = (x+radius+1).clamp(0, width);
        final sum = integral[y1*stride+x1] - integral[y0*stride+x1] - integral[y1*stride+x0] + integral[y0*stride+x0];
        final area = (x1-x0)*(y1-y0);
        final bg = area == 0 ? 255.0 : sum/area;
        normalized[y*width+x] = (gray[y*width+x]*255/math.max(1,bg)).round().clamp(0,255);
      }
    }
    return normalized;
  }

  double _darkRatio(Uint8List gray, int width, int height, int cx, int cy) {
    const radius = 7, darkCutoff = 185;
    var dark = 0, total = 0;
    for (var y=-radius; y<=radius; y++) {
      for (var x=-radius; x<=radius; x++) {
        if (x*x+y*y > radius*radius) continue;
        final px=cx+x, py=cy+y;
        if (px<0 || py<0 || px>=width || py>=height) continue;
        if (gray[py*width+px] < darkCutoff) dark++;
        total++;
      }
    }
    return total == 0 ? 0 : dark/total;
  }
}

class _CornerCandidate {
  const _CornerCandidate(this.point, this.side, this.fill, this.paperScore);
  final ScanPoint point;
  final double side, fill, paperScore;
  double get localScore => paperScore * 2 + fill - (side / 1000);
}

List<List<double>> _detectCornerCoordinates(Uint8List bytes) => OmrScannerService()
    ._detectCornersSync(bytes).map((p) => <double>[p.x, p.y]).toList(growable: false);

Uint8List _warpPageInBackground(Uint8List bytes, List<List<double>> points) {
  var source = imglib.decodeImage(bytes);
  if (source == null) throw StateError('تعذر قراءة الصورة.');
  var corners = points.map((p) => ScanPoint(p[0], p[1])).toList(growable: false);
  if (source.width > 1600) {
    final scale = 1600 / source.width;
    source = imglib.copyResize(source, width: 1600);
    corners = corners.map((p) => ScanPoint(p.x*scale, p.y*scale)).toList(growable: false);
  }
  return Uint8List.fromList(imglib.encodeJpg(OmrScannerService()._warp(source, corners), quality: 92));
}

Uint8List _normalizeEncodedPageInBackground(Uint8List bytes) {
  final image = imglib.decodeImage(bytes);
  if (image == null) throw StateError('تعذر تجهيز صورة الورقة للتصحيح.');
  return OmrScannerService()._normalizeForLighting(image);
}
