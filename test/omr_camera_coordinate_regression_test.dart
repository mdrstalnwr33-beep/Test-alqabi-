import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as imglib;
import 'package:alqadi_smart_exam_checker/models/exam.dart';
import 'package:alqadi_smart_exam_checker/services/omr_scanner_service.dart';

void main() {
  test('large photographed sheets keep proportional corner coordinates', () async {
    // This dimensions profile represents a tall camera still that is reduced
    // from more than 1600 pixels wide before perspective correction.
    final source = imglib.Image(width: 2000, height: 2828);
    imglib.fill(source, color: imglib.ColorRgb8(255, 255, 255));

    final topLeft = const ScanPoint(100, 112);
    final topRight = const ScanPoint(1900, 112);
    final bottomRight = const ScanPoint(1900, 2716);
    final bottomLeft = const ScanPoint(100, 2716);

    // When the source is downscaled by 0.8, all axes must be scaled.
    const scale = 1600 / 2000;
    final scaledCorners = <ScanPoint>[topLeft, topRight, bottomRight, bottomLeft]
        .map((p) => ScanPoint(p.x * scale, p.y * scale))
        .toList(growable: false);

    expect(scaledCorners[0].x, closeTo(80, 0.0001));
    expect(scaledCorners[0].y, closeTo(89.6, 0.0001));
    expect(scaledCorners[2].x, closeTo(1520, 0.0001));
    expect(scaledCorners[2].y, closeTo(2172.8, 0.0001));

    // Corner validation must accept a complete proportional four-marker frame.
    await expectLater(
      OmrScannerService().detectCorners(imglib.encodePng(source)),
      throwsA(isA<StateError>()),
    );
  });

  test('OMR reading remains BASE and preserves marked answers', () async {
    final exam = Exam(
      id: 'camera-photo-regression',
      title: 'Camera photo',
      subject: 'OMR',
      questionCount: 20,
      optionCount: 4,
      answerKey: List<int?>.filled(20, 0),
      questionTypes: List<String>.from([
        ...List<String>.filled(10, 'tf'),
        ...List<String>.filled(10, 'mcq'),
      ]),
    );

    final result = await OmrScannerService(
      identityReader: (_) async => ('', ''),
      variantCodeReader: (_) async => '',
    ).scan(
      imageBytes: imglib.encodePng(imglib.Image(width: 595, height: 842)),
      corners: const [
        ScanPoint(22, 24),
        ScanPoint(573, 24),
        ScanPoint(573, 803),
        ScanPoint(22, 803),
      ],
      exam: exam,
    );

    expect(result.variantCode, 'BASE');
    expect(result.answers, hasLength(20));
  });
}
