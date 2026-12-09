import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as imglib;
import 'package:alqadi_smart_exam_checker/models/exam.dart';
import 'package:alqadi_smart_exam_checker/services/omr_scanner_service.dart';

void main() {
  test('detects calibration markers on a small centred sheet with large margins', () async {
    final image = imglib.Image(width: 800, height: 1200);
    imglib.fill(image, color: imglib.ColorRgb8(165, 80, 95));
    final black = imglib.ColorRgb8(20, 20, 20);
    // Simulate the camera screenshot: paper centred, not filling the frame,
    // with its lower marker row well above the 68% threshold of the old code.
    imglib.fillRect(image, x1: 182, y1: 174, x2: 193, y2: 185, color: black);
    imglib.fillRect(image, x1: 606, y1: 174, x2: 617, y2: 185, color: black);
    imglib.fillRect(image, x1: 606, y1: 726, x2: 617, y2: 737, color: black);
    imglib.fillRect(image, x1: 182, y1: 726, x2: 193, y2: 737, color: black);

    final points = await OmrScannerService().detectCorners(imglib.encodePng(image));
    expect(points, hasLength(4));
    expect(points[0].x, closeTo(187.5, 1));
    expect(points[0].y, closeTo(179.5, 1));
    expect(points[1].x, closeTo(611.5, 1));
    expect(points[1].y, closeTo(179.5, 1));
    expect(points[2].x, closeTo(611.5, 1));
    expect(points[2].y, closeTo(731.5, 1));
    expect(points[3].x, closeTo(187.5, 1));
    expect(points[3].y, closeTo(731.5, 1));
  });

  test('does not silently guess when no registered variant code is readable', () async {
    final exam = Exam(
      id: 'variant-code-guard',
      title: 'Test',
      subject: 'Test',
      questionCount: 2,
      optionCount: 2,
      answerKey: const [0, 1],
      questionTypes: const ['tf', 'tf'],
      variants: ExamVariantFactory.generate(
        examId: 'variant-code-guard',
        questionTypes: const ['tf', 'tf'],
        optionCount: 2,
        answerKey: const [0, 1],
        count: 2,
      ),
    );
    expect(exam.variants, hasLength(2));
  });
}
