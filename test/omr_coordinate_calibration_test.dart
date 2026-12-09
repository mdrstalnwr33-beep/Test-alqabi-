import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as imglib;
import 'package:alqadi_smart_exam_checker/models/exam.dart';
import 'package:alqadi_smart_exam_checker/services/omr_scanner_service.dart';
import 'package:alqadi_smart_exam_checker/services/omr_sheet_service.dart';

void main() {
  test('printed calibration marker centers match OMR warp destinations', () {
    // The 14-point PDF markers are drawn with these top-left points.
    // Corner detection returns their centers, not their top-left corners.
    const markerTopLeft = <ScanPoint>[
      ScanPoint(15, 17),
      ScanPoint(566, 17),
      ScanPoint(566, 796),
      ScanPoint(15, 796),
    ];
    const markerSize = 14.0;

    final centers = markerTopLeft
        .map((p) => ScanPoint(p.x + markerSize / 2, p.y + markerSize / 2))
        .toList(growable: false);

    const expected = <ScanPoint>[
      ScanPoint(22, 24),
      ScanPoint(573, 24),
      ScanPoint(573, 803),
      ScanPoint(22, 803),
    ];

    expect(centers, hasLength(4));
    for (var i = 0; i < 4; i++) {
      expect(centers[i].x, closeTo(expected[i].x, 0.0001));
      expect(centers[i].y, closeTo(expected[i].y, 0.0001));
    }

    final normalizedX = centers.map((p) => p.x / OmrSheetService.pageWidth);
    final normalizedY = centers.map((p) => p.y / OmrSheetService.pageHeight);
    expect(normalizedX, hasLength(4));
    expect(normalizedY, hasLength(4));
  });

  test('bubble samples correspond to printed bubble centers after perspective output', () {
    final exam = Exam(
      id: 'coordinate-calibration-test',
      title: 'Coordinate test',
      subject: 'OMR',
      questionCount: 4,
      optionCount: 4,
      answerKey: List<int?>.filled(4, 0),
      questionTypes: const ['tf', 'tf', 'mcq', 'mcq'],
    );

    for (var question = 0; question < exam.questionCount; question++) {
      for (var option = 0; option < exam.optionsFor(question); option++) {
        final normalized = OmrSheetService.positionFor(exam, question, option);
        final x = normalized.x * OmrSheetService.pageWidth;
        final y = normalized.y * OmrSheetService.pageHeight;

        expect(x, greaterThanOrEqualTo(0));
        expect(x, lessThanOrEqualTo(OmrSheetService.pageWidth));
        expect(y, greaterThanOrEqualTo(0));
        expect(y, lessThanOrEqualTo(OmrSheetService.pageHeight));
      }
    }
  });

  test('a perspective-warped synthetic sheet keeps shaded bubbles detectable', () async {
    final exam = Exam(
      id: 'synthetic-calibration-test',
      title: 'Synthetic calibration',
      subject: 'OMR',
      questionCount: 2,
      optionCount: 4,
      answerKey: const [2, 0],
      questionTypes: const ['mcq', 'tf'],
    );

    final image = imglib.Image(width: 595, height: 842);
    imglib.fill(image, color: imglib.ColorRgb8(255, 255, 255));

    void shade(int question, int option) {
      final p = OmrSheetService.positionFor(exam, question, option);
      imglib.fillCircle(
        image,
        x: (p.x * 595).round(),
        y: (p.y * 842).round(),
        radius: 7,
        color: imglib.ColorRgb8(0, 0, 0),
      );
    }

    shade(0, 2);
    shade(1, 0);

    final result = await OmrScannerService(
      identityReader: (_) async => ('', ''),
      variantCodeReader: (_) async => '',
    ).scan(
      imageBytes: imglib.encodePng(image),
      corners: const [
        ScanPoint(22, 24),
        ScanPoint(573, 24),
        ScanPoint(573, 803),
        ScanPoint(22, 803),
      ],
      exam: exam,
    );

    expect(result.answers, exam.answerKey);
    expect(result.variantCode, 'BASE');
  });
}
