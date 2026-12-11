import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as imglib;
import 'package:alqadi_smart_exam_checker/models/exam.dart';
import 'package:alqadi_smart_exam_checker/services/omr_scanner_service.dart';
import 'package:alqadi_smart_exam_checker/services/omr_sheet_service.dart';

void main() {
  test('cleans only an OCR field caption from an Arabic student name', () {
    expect(
      OmrScannerService.cleanStudentName('اسم الطالب: عبد الطالب محمد'),
      'عبد الطالب محمد',
    );
    expect(
      OmrScannerService.cleanStudentName('رقم الجلوس: ٧٦'),
      '',
    );
  });

  test('rejects Arabic-looking OCR noise as a student name', () {
    expect(OmrScannerService.isLikelyStudentName('ا ب ت ث'), isFalse);
    expect(OmrScannerService.isLikelyStudentName('اسم الطالب'), isFalse);
    expect(OmrScannerService.isLikelyStudentName('محمد أحمد علي'), isTrue);
  });

  test('keeps and accepts English student names as well as Arabic names', () {
    expect(OmrScannerService.cleanStudentName('John Smith'), 'John Smith');
    expect(OmrScannerService.isLikelyStudentName('John Smith'), isTrue);
    expect(OmrScannerService.cleanStudentName('اسم الطالب: محمد أحمد علي'), 'محمد أحمد علي');
    expect(OmrScannerService.isLikelyStudentName('محمد أحمد علي'), isTrue);
  });

  Exam makeExam() => Exam(
    id: 'scanner-test-123456',
    title: 'اختبار تجريبي',
    subject: 'العلوم',
    questionCount: 2,
    optionCount: 4,
    answerKey: const [2, 0],
    questionTypes: const ['mcq', 'tf'],
  );

  List<ScanPoint> corners() => const [
    ScanPoint(22, 24),
    ScanPoint(573, 24),
    ScanPoint(573, 803),
    ScanPoint(22, 803),
  ];

  OmrScannerService scanner() => OmrScannerService(
    identityReader: (_) async => ('', ''),
    variantCodeReader: (_) async => '',
  );

  imglib.Image blankSheet() {
    final image = imglib.Image(width: 595, height: 842);
    imglib.fill(image, color: imglib.ColorRgb8(255, 255, 255));
    return image;
  }

  imglib.Image sheetWithCornerMarkers() {
    final image = blankSheet();
    final black = imglib.ColorRgb8(0, 0, 0);
    imglib.fillRect(image, x1: 15, y1: 17, x2: 28, y2: 30, color: black);
    imglib.fillRect(image, x1: 566, y1: 17, x2: 579, y2: 30, color: black);
    imglib.fillRect(image, x1: 566, y1: 796, x2: 579, y2: 809, color: black);
    imglib.fillRect(image, x1: 15, y1: 796, x2: 28, y2: 809, color: black);
    return image;
  }

  void shade(imglib.Image image, Exam exam, int question, int option) {
    final p = OmrSheetService.positionFor(exam, question, option);
    imglib.fillCircle(
      image,
      x: (p.x * 595).round(),
      y: (p.y * 842).round(),
      radius: 7,
      color: imglib.ColorRgb8(0, 0, 0),
    );
  }


  test('automatically detects the four fixed page-corner markers', () async {
    final image = sheetWithCornerMarkers();
    final detected = await OmrScannerService().detectCorners(imglib.encodePng(image));
    expect(detected, hasLength(4));
    expect(detected[0].x, closeTo(22, 1));
    expect(detected[0].y, closeTo(24, 1));
    expect(detected[1].x, closeTo(573, 1));
    expect(detected[1].y, closeTo(24, 1));
    expect(detected[2].x, closeTo(573, 1));
    expect(detected[2].y, closeTo(803, 1));
    expect(detected[3].x, closeTo(22, 1));
    expect(detected[3].y, closeTo(803, 1));
  });

  test('detects corner markers when the paper has background margins in camera photo', () async {
    final image = imglib.Image(width: 800, height: 1100);
    imglib.fill(image, color: imglib.ColorRgb8(180, 180, 180));
    final black = imglib.ColorRgb8(0, 0, 0);
    // The page is smaller than the camera frame; marker centers are no
    // longer at the fixed A4 coordinates relative to the whole photograph.
    imglib.fillRect(image, x1: 103, y1: 123, x2: 116, y2: 136, color: black);
    imglib.fillRect(image, x1: 683, y1: 123, x2: 696, y2: 136, color: black);
    imglib.fillRect(image, x1: 683, y1: 963, x2: 696, y2: 976, color: black);
    imglib.fillRect(image, x1: 103, y1: 963, x2: 116, y2: 976, color: black);

    final detected = await OmrScannerService().detectCorners(imglib.encodePng(image));
    expect(detected, hasLength(4));
    expect(detected[0].x, closeTo(109.5, 1));
    expect(detected[0].y, closeTo(129.5, 1));
    expect(detected[1].x, closeTo(689.5, 1));
    expect(detected[1].y, closeTo(129.5, 1));
    expect(detected[2].x, closeTo(689.5, 1));
    expect(detected[2].y, closeTo(969.5, 1));
    expect(detected[3].x, closeTo(109.5, 1));
    expect(detected[3].y, closeTo(969.5, 1));
  });

  test('ignores printed outlines of empty bubbles and reads only filled centers', () async {
    final exam = makeExam();
    final image = blankSheet();
    final outline = imglib.ColorRgb8(0, 0, 0);
    for (var q = 0; q < exam.questionCount; q++) {
      for (var option = 0; option < exam.optionsFor(q); option++) {
        final p = OmrSheetService.positionFor(exam, q, option);
        final cx = (p.x * 595).round();
        final cy = (p.y * 842).round();
        imglib.fillCircle(image, x: cx, y: cy, radius: 13, color: outline);
        imglib.fillCircle(
          image,
          x: cx,
          y: cy,
          radius: 11,
          color: imglib.ColorRgb8(255, 255, 255),
        );
      }
    }
    // Mark only option D for MCQ and the first option for true/false.
    shade(image, exam, 0, 3);
    shade(image, exam, 1, 0);

    final result = await scanner().scan(
      imageBytes: imglib.encodePng(image),
      corners: corners(),
      exam: exam,
    );

    expect(result.answers, [3, 0]);
    expect(result.ambiguousQuestions, isEmpty);
    expect(result.blankQuestions, isEmpty);
  });

  test('detects a faint corner marker without mistaking a filled bubble for a corner', () async {
    final image = blankSheet();
    final black = imglib.ColorRgb8(0, 0, 0);
    imglib.fillRect(image, x1: 15, y1: 17, x2: 28, y2: 30, color: black);
    imglib.fillRect(image, x1: 566, y1: 17, x2: 579, y2: 30, color: black);
    imglib.fillRect(image, x1: 566, y1: 796, x2: 579, y2: 809, color: black);
    imglib.fillRect(image, x1: 15, y1: 796, x2: 28, y2: 809,
        color: imglib.ColorRgb8(150, 135, 130));
    shade(image, makeExam(), 0, 0);
    final detected = await OmrScannerService().detectCorners(imglib.encodePng(image));
    expect(detected, hasLength(4));
    expect(detected[3].x, closeTo(22, 2));
    expect(detected[3].y, closeTo(803, 2));
  });

  test('reads a black-pen mark and preserves a blank answer', () async {
    final exam = makeExam();
    final image = blankSheet();
    shade(image, exam, 0, 2);

    final result = await scanner().scan(
      imageBytes: imglib.encodePng(image),
      corners: corners(),
      exam: exam,
    );

    expect(result.answers[0], 2);
    expect(result.answers[1], isNull);
    expect(result.blankQuestions, [1]);
    expect(result.ambiguousQuestions, isEmpty);
    expect(result.isAbsent, isFalse);
  });

  test('flags two equally shaded choices as ambiguous', () async {
    final exam = makeExam();
    final image = blankSheet();
    shade(image, exam, 0, 0);
    shade(image, exam, 0, 1);

    final result = await scanner().scan(
      imageBytes: imglib.encodePng(image),
      corners: corners(),
      exam: exam,
    );

    expect(result.answers[0], isNull);
    expect(result.ambiguousQuestions, [2]);
    expect(result.isAbsent, isFalse);
  });

  test('marks a completely unshaded paper as absent', () async {
    final exam = makeExam();
    final result = await scanner().scan(
      imageBytes: imglib.encodePng(blankSheet()),
      corners: corners(),
      exam: exam,
    );
    expect(result.answers, [null, null]);
    expect(result.blankQuestions, [2, 1]);
    expect(result.ambiguousQuestions, isEmpty);
    expect(result.isAbsent, isTrue);
    // No variants exist in this exam and the injected OCR reader returned
    // an empty code; the scanner must still identify the original BASE key.
    expect(result.variantCode, 'BASE');
  });

  test('still scans the original BASE sheet after variants have been generated', () async {
    final base = makeExam();
    final variant = ExamVariantFactory.generate(
      examId: base.id,
      questionTypes: base.questionTypes,
      optionCount: base.optionCount,
      answerKey: base.answerKey,
      count: 1,
    ).single;
    final exam = base.copyWith(variants: [variant]);
    final image = blankSheet();
    shade(image, exam, 0, 2);
    shade(image, exam, 1, 0);
    final baseScanner = OmrScannerService(
      identityReader: (_) async => ('', ''),
      variantCodeReader: (_) async => 'BASE',
    );

    final result = await baseScanner.scan(
      imageBytes: imglib.encodePng(image),
      corners: corners(),
      exam: exam,
    );

    expect(result.answers, exam.answerKey);
    expect(result.variantCode, 'BASE');
    expect(result.correctCount, exam.questionCount);
  });

  test('maps a shuffled variant correctly when OCR appends one extra code digit', () async {
    final base = makeExam();
    final variant = ExamVariantFactory.generate(
      examId: base.id,
      questionTypes: base.questionTypes,
      optionCount: base.optionCount,
      answerKey: base.answerKey,
      count: 1,
    ).single;
    final exam = base.copyWith(variants: [variant]);
    final layoutExam = exam.copyWith(
      questionTypes: variant.questionOrder.map((i) => exam.questionTypes[i]).toList(),
    );
    final image = blankSheet();
    for (var displayedQuestion = 0; displayedQuestion < exam.questionCount; displayedQuestion++) {
      final displayedAnswer = variant.getDisplayedAnswer(displayedQuestion, exam.answerKey);
      shade(image, layoutExam, displayedQuestion, displayedAnswer!);
    }
    final codeWithOcrNoise = '${variant.code}7';
    final variantScanner = OmrScannerService(
      identityReader: (_) async => ('', ''),
      variantCodeReader: (_) async => codeWithOcrNoise,
    );

    final result = await variantScanner.scan(
      imageBytes: imglib.encodePng(image),
      corners: corners(),
      exam: exam,
    );

    expect(result.answers, exam.answerKey);
    expect(result.variantCode, variant.code);
    expect(result.questionOrder, variant.questionOrder);
    expect(result.variantAnswerKey, variant.getAnswerKey(exam.answerKey));
    for (var originalQuestion = 0; originalQuestion < exam.questionCount; originalQuestion++) {
      expect(
        result.questionNumbers[originalQuestion],
        variant.questionOrder.indexOf(originalQuestion) + 1,
      );
      expect(
        result.optionDisplayIndex[originalQuestion],
        List<int>.generate(
          exam.optionsFor(originalQuestion),
          (option) => variant.optionOrder[originalQuestion].indexOf(option),
        ),
      );
    }
  });

  test('maps each shuffled true/false label back to its original answer', () async {
    final base = Exam(
      id: 'tf-order-regression', title: 'اختبار صح وخطأ', subject: 'العلوم',
      questionCount: 3, optionCount: 4, answerKey: const [0, 0, 1],
      questionTypes: const ['tf', 'tf', 'tf'],
    );
    final variant = ExamVariant(
      code: 'Q1234-001', questionOrder: const [0, 1, 2],
      optionOrder: const [[0, 1], [1, 0], [0, 1]],
    ).withAnswerKey(base.answerKey);
    final exam = base.copyWith(variants: [variant]);
    final image = blankSheet();
    final layout = base;
    for (var displayedQ = 0; displayedQ < 3; displayedQ++) {
      final originalQ = variant.questionOrder[displayedQ];
      final correctOriginal = base.answerKey[originalQ]!;
      final displayedOption = variant.optionOrder[originalQ].indexOf(correctOriginal);
      shade(image, layout, displayedQ, displayedOption);
    }
    final reader = OmrScannerService(
      identityReader: (_) async => ('', ''),
      variantCodeReader: (_) async => variant.code,
    );
    final result = await reader.scan(
      imageBytes: imglib.encodePng(image), corners: corners(), exam: exam,
    );
    expect(result.answers, base.answerKey);
    expect(result.variantAnswerKey, [0, 1, 1]);
    expect(result.displayedAnswers, [0, 1, 1]);
    expect(result.correctCount, 3);
    expect(result.ambiguousQuestions, isEmpty);
    expect(result.blankQuestions, isEmpty);
  });
  test('stores a distinct transformed answer key for each generated variant', () {
    final base = makeExam();
    final variants = ExamVariantFactory.generate(
      examId: base.id,
      questionTypes: base.questionTypes,
      optionCount: base.optionCount,
      answerKey: base.answerKey,
      count: 2,
    );

    expect(variants, hasLength(2));
    for (final variant in variants) {
      expect(variant.displayedAnswerKey, hasLength(base.questionCount));
      expect(variant.displayedAnswerKey, variant.buildDisplayedAnswerKey(base.answerKey));
      final restored = variant.mapDisplayedAnswersToOriginal(variant.displayedAnswerKey);
      expect(restored, base.answerKey);
      final saved = ExamVariant.fromJson(variant.toJson());
      expect(saved.displayedAnswerKey, variant.displayedAnswerKey);
    }
    expect(variants.map((v) => v.code).toSet(), hasLength(2));
  });

  test('rejects corners supplied in the wrong order', () async {
    final image = blankSheet();
    await expectLater(
      OmrScannerService().scan(
        imageBytes: imglib.encodePng(image),
        corners: const [
          ScanPoint(29, 197),
          ScanPoint(557, 815),
          ScanPoint(557, 197),
          ScanPoint(29, 815),
        ],
        exam: makeExam(),
      ),
      throwsArgumentError,
    );
  });
}
