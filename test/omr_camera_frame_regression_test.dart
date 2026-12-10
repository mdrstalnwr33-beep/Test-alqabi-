import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as imglib;
import 'package:alqadi_smart_exam_checker/services/omr_scanner_service.dart';

void main() {
  test('finds four markers on a small page inside a patterned-background frame', () async {
    final image = imglib.Image(width: 720, height: 1280);
    imglib.fill(image, color: imglib.ColorRgb8(115, 42, 48));
    // Page patch with mild shadow; marker positions are deliberately away
    // from the old assumed 15%/85% image coordinates.
    imglib.fillRect(image, x1: 120, y1: 245, x2: 600, y2: 930,
        color: imglib.ColorRgb8(210, 210, 200));
    final black = imglib.ColorRgb8(15, 15, 15);
    imglib.fillRect(image, x1: 135, y1: 260, x2: 148, y2: 273, color: black);
    imglib.fillRect(image, x1: 572, y1: 260, x2: 585, y2: 273, color: black);
    imglib.fillRect(image, x1: 572, y1: 902, x2: 585, y2: 915, color: black);
    imglib.fillRect(image, x1: 135, y1: 902, x2: 148, y2: 915, color: black);

    final points = await OmrScannerService().detectCorners(imglib.encodePng(image));
    expect(points, hasLength(4));
    expect(points[0].x, closeTo(141.5, 2));
    expect(points[0].y, closeTo(266.5, 2));
    expect(points[1].x, closeTo(578.5, 2));
    expect(points[1].y, closeTo(266.5, 2));
    expect(points[2].x, closeTo(578.5, 2));
    expect(points[2].y, closeTo(908.5, 2));
    expect(points[3].x, closeTo(141.5, 2));
    expect(points[3].y, closeTo(908.5, 2));
  });
}
