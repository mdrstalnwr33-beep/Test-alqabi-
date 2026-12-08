import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as imglib;
import '../models/exam.dart';
import '../services/omr_scanner_service.dart';
import '../services/omr_sheet_service.dart';

class LiveScanCapture {
  const LiveScanCapture({required this.photo, required this.readout});
  final XFile photo;
  final OmrReadout readout;
}

class LiveAutoScanScreen extends StatefulWidget {
  const LiveAutoScanScreen({super.key, required this.exam});
  final Exam exam;
  @override
  State<LiveAutoScanScreen> createState() => _LiveAutoScanScreenState();
}

class _LiveAutoScanScreenState extends State<LiveAutoScanScreen> {
  final OmrScannerService _scanner = OmrScannerService();
  CameraController? _controller;
  Timer? _autoCaptureTimer;
  bool _starting = true, _capturing = false, _frameBusy = false, _cornersFound = false, _flashEnabled = false;
  int _stableFrames = 0, _frameNumber = 0;
  int _lastFrameWidth = 0, _lastFrameHeight = 0;
  List<ScanPoint> _lastCorners = const [];
  String _message = 'وجّه الكاميرا نحو ورقة الإجابة كاملة';
  XFile? _photo;
  OmrReadout? _readout;

  @override
  void initState() { super.initState(); _startCamera(); }

  Future<void> _startCamera() async {
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) throw StateError('لا توجد كاميرا متاحة.');
      final camera = cameras.firstWhere((c) => c.lensDirection == CameraLensDirection.back, orElse: () => cameras.first);
      final controller = CameraController(camera, ResolutionPreset.high, enableAudio: false, imageFormatGroup: ImageFormatGroup.yuv420);
      await controller.initialize();
      if (!mounted) { await controller.dispose(); return; }
      _controller = controller;
      await controller.startImageStream(_analyzeFrame);
      if (mounted) {
        setState(() { _starting = false; _message = 'ضع الورقة كاملة أمام الكاميرا ثم اضغط زر الالتقاط اليدوي'; });
        // Wait until all four printed markers are detected and stable before
        // taking a still photo. A timer from camera startup captured the room
        // or a partly framed sheet before the user had aligned the page.
      }
    } catch (e) {
      if (mounted) setState(() { _starting = false; _message = 'تعذر تشغيل الكاميرا: $e'; });
    }
  }

  Future<void> _toggleFlash() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized || _capturing) return;
    final enable = !_flashEnabled;
    try {
      await controller.setFlashMode(enable ? FlashMode.torch : FlashMode.off);
      if (mounted) setState(() => _flashEnabled = enable);
    } catch (e) {
      if (mounted) {
        setState(() => _flashEnabled = false);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('فلاش الهاتف غير متاح أو تعذر تشغيله على هذه الكاميرا.')),
        );
      }
    }
  }

  Future<void> _analyzeFrame(CameraImage frame) async {
    // Five preview analyses per second are sufficient for stable-corner detection;
    // running connected-component detection on every other camera frame can
    // starve the camera stream on mid-range Android devices.
    if (_frameBusy || _capturing || ++_frameNumber % 6 != 0) return;
    _frameBusy = true;
    try {
      final corners = await _scanner.detectCorners(_grayFrameAsJpeg(frame));
      final stable = _sameCorners(_lastCorners, corners, frame.width, frame.height);
      _stableFrames = stable ? _stableFrames + 1 : 1;
      _lastCorners = corners;
      if (mounted) setState(() {
        _cornersFound = true;
        _message = 'تم التعرف على الورقة — اضغط زر الالتقاط عندما تصبح الورقة واضحة وكاملة';
      });
      // Capture is deliberately manual: no timer can take a photo before
      // the user confirms framing, focus and lighting. The still image gets
      // its own corner detection before any answers are scored.
    } catch (_) {
      _stableFrames = 0; _lastCorners = const [];
      _autoCaptureTimer?.cancel();
      _autoCaptureTimer = null;
      if (mounted && _cornersFound) setState(() { _cornersFound = false; _message = 'أظهر الورقة كاملة وثبّت الهاتف حتى تثبت الزوايا الأربع'; });
    } finally { _frameBusy = false; }
  }

  void _scheduleAutomaticCapture(Duration delay) {
    _autoCaptureTimer?.cancel();
    _autoCaptureTimer = Timer(delay, () {
      _autoCaptureTimer = null;
      if (mounted && !_capturing && _readout == null && _photo == null &&
          _stableFrames >= 5 && _lastCorners.length == 4) {
        _captureAndAnalyze();
      }
    });
  }

  Future<OmrReadout> _readCapturedPhoto(XFile photo, {String? variantCodeOverride}) async {
    final bytes = await photo.readAsBytes();
    final decoded = imglib.decodeImage(bytes);
    List<ScanPoint>? mappedCorners;
    if (decoded != null && _lastCorners.length == 4 && _lastFrameWidth > 0 && _lastFrameHeight > 0) {
      final previewAspect = _lastFrameWidth / _lastFrameHeight;
      final photoAspect = decoded.width / decoded.height;
      final aspectDifference = (previewAspect - photoAspect).abs() / previewAspect;
      // Preview and still capture can use different resolutions. Reuse the
      // already detected marker centers when their orientation/aspect match.
      if (aspectDifference <= 0.08) {
        mappedCorners = _lastCorners.map((p) => ScanPoint(
          p.x * decoded.width / _lastFrameWidth,
          p.y * decoded.height / _lastFrameHeight,
        )).toList(growable: false);
      }
    }
    // The still photo can have a different crop, orientation, or resolution
    // from the preview YUV stream. Reusing preview coordinates in that case
    // shifts every bubble and produces a plausible-looking but wrong grade.
    // Prefer detecting the four markers on the exact still image being read;
    // retain preview coordinates only as a fallback for difficult lighting.
    // Never score a still photo using coordinates borrowed from the live
    // preview. The camera may crop/rotate the still image differently; even a
    // small shift moves every bubble sample. If the still markers cannot be
    // found, stop and ask for a clearer photo rather than risk a wrong grade.
    final stillCorners = await _scanner.detectCorners(bytes);
    return _scanner.scan(
      imageBytes: bytes,
      corners: stillCorners,
      exam: widget.exam,
      variantCodeOverride: variantCodeOverride,
    ).timeout(
      const Duration(seconds: 25),
      onTimeout: () => throw TimeoutException('انتهت مهلة قراءة الورقة.'),
    );
  }

  Future<void> _retryProcessing({String? variantCodeOverride}) async {
    final photo = _photo;
    if (photo == null || _capturing) return;
    setState(() { _capturing = true; _message = 'تُعاد معالجة الصورة المحفوظة…'; });
    try {
      final readout = await _readCapturedPhoto(photo, variantCodeOverride: variantCodeOverride);
      if (!mounted) return;
      setState(() { _readout = readout; _capturing = false; _message = 'اكتملت القراءة'; });
    } catch (e) {
      if (!mounted) return;
      setState(() { _capturing = false; _message = 'تعذرت قراءة الصورة المحفوظة: $e'; });
    }
  }

  Future<void> _enterVariantCode() async {
    final controller = TextEditingController();
    final code = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('إدخال كود النموذج'),
        content: TextField(
          controller: controller,
          textCapitalization: TextCapitalization.characters,
          textDirection: TextDirection.ltr,
          decoration: const InputDecoration(
            labelText: 'مثال: Q1611-004',
            hintText: 'Q1611-004',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text.trim()), child: const Text('متابعة')),
        ],
      ),
    );
    final entered = code?.trim().toUpperCase() ?? '';
    controller.dispose();
    if (entered.isEmpty || !mounted) return;
    await _retryProcessing(variantCodeOverride: entered);
  }

  Widget _captureErrorView() {
    final photo = _photo!;
    return SafeArea(child: Column(children: [
      Expanded(child: Image.file(File(photo.path), fit: BoxFit.contain, errorBuilder: (_, __, ___) => const Center(child: Text('تم الاحتفاظ بالصورة، لكن تعذر عرض المعاينة.')))),
      Padding(padding: const EdgeInsets.all(12), child: Text(_message, textAlign: TextAlign.center)),
      Padding(padding: const EdgeInsets.fromLTRB(12, 4, 12, 8), child: Row(children: [
        Expanded(child: OutlinedButton.icon(onPressed: _retry, icon: const Icon(Icons.camera_alt), label: const Text('إعادة التصوير'))),
        const SizedBox(width: 10),
        Expanded(child: FilledButton.icon(onPressed: _capturing ? null : _retryProcessing, icon: const Icon(Icons.refresh), label: const Text('إعادة المعالجة'))),
      ])),
      if (widget.exam.variants.isNotEmpty)
        Padding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 12), child: OutlinedButton.icon(
          onPressed: _capturing ? null : _enterVariantCode,
          icon: const Icon(Icons.keyboard),
          label: const Text('إدخال كود النموذج يدوياً'),
        )),
    ]));
  }

  Uint8List _grayFrameAsJpeg(CameraImage frame) {
    final image = imglib.Image(width: frame.width, height: frame.height);
    final plane = frame.planes.first, data = plane.bytes;
    for (var y = 0; y < frame.height; y++) {
      final row = y * plane.bytesPerRow;
      for (var x = 0; x < frame.width; x++) {
        final value = data[row + x * (plane.bytesPerPixel ?? 1)];
        image.setPixelRgb(x, y, value, value, value);
      }
    }
    var oriented = image;
    final rotation = _controller?.description.sensorOrientation ?? 0;
    if (rotation == 90 || rotation == 180 || rotation == 270) oriented = imglib.copyRotate(image, angle: rotation);
    _lastFrameWidth = oriented.width;
    _lastFrameHeight = oriented.height;
    return Uint8List.fromList(imglib.encodeJpg(oriented, quality: 65));
  }

  bool _sameCorners(List<ScanPoint> a, List<ScanPoint> b, int width, int height) {
    if (a.length != 4 || b.length != 4) return false;
    for (var i = 0; i < 4; i++) {
      final dx = a[i].x - b[i].x, dy = a[i].y - b[i].y;
      // Handheld preview frames naturally shift by several dozen pixels.
      // Allow moderate movement while still rejecting large page/camera motion;
      // the final still photo is independently re-detected before OMR reading.
      if (dx * dx + dy * dy > (width * width + height * height) * 0.01) return false;
    }
    return true;
  }

  Future<void> _captureAndAnalyze() async {
    if (_capturing || _readout != null || _photo != null) return;
    _capturing = true;
    XFile? capturedPhoto;
    _autoCaptureTimer?.cancel();
    _autoCaptureTimer = null;
    try {
      final controller = _controller;
      if (controller == null || !controller.value.isInitialized) throw StateError('الكاميرا غير جاهزة.');
      await controller.stopImageStream();
      await SystemSound.play(SystemSoundType.alert);
      await HapticFeedback.mediumImpact();
      capturedPhoto = await controller.takePicture();
      if (mounted) setState(() { _photo = capturedPhoto; _message = 'تم التقاط الصورة — جارٍ قراءة الإجابات…'; });
      final readout = await _readCapturedPhoto(capturedPhoto);
      if (!mounted) return;
      setState(() { _readout = readout; _capturing = false; _message = 'اكتملت القراءة — الأخضر صحيح والأحمر خاطئ'; });
    } catch (e) {
      if (!mounted) return;
      // Keep the captured still image when OMR reading fails. This prevents
      // an endless capture/retry loop and lets the user retry processing the
      // exact same photo or retake it after adjusting the page.
      setState(() {
        _photo = capturedPhoto;
        _readout = null;
        _capturing = false;
        _stableFrames = 0;
        _lastCorners = const [];
        _cornersFound = false;
        _message = 'تم التقاط الصورة لكن تعذرت قراءتها: $e';
      });
      final controller = _controller;
      if (capturedPhoto == null && controller != null &&
          controller.value.isInitialized && !controller.value.isStreamingImages) {
        await controller.startImageStream(_analyzeFrame);
      }
    }
  }

  List<_BubbleMark> _marks(OmrReadout r) {
    final matches = widget.exam.variants.where((x) => x.code == r.variantCode).toList();
    final v = matches.isEmpty ? null : matches.first;
    final layout = v == null ? widget.exam : Exam(
      id: widget.exam.id, title: widget.exam.title, subject: widget.exam.subject,
      questionCount: widget.exam.questionCount, optionCount: widget.exam.optionCount,
      answerKey: widget.exam.answerKey,
      questionTypes: v.questionOrder.map((q) => widget.exam.questionTypes[q]).toList(),
    );
    final result = <_BubbleMark>[];
    for (var q = 0; q < r.displayedMarkedOptions.length; q++) {
      final selected = r.displayedMarkedOptions[q];
      final key = q < r.variantAnswerKey.length ? r.variantAnswerKey[q] : null;
      if (selected.isEmpty) {
        // An unanswered question is still an incorrect response: mark the
        // expected bubble red so blank answers are visible on the reviewed sheet.
        if (key != null && key >= 0 && q < r.variantAnswerKey.length &&
            key < layout.optionsFor(q)) {
          final p = OmrSheetService.positionFor(layout, q, key);
          result.add(_BubbleMark(p.x, p.y, Colors.red));
        }
      } else {
        for (final option in selected) {
          final p = OmrSheetService.positionFor(layout, q, option);
          result.add(_BubbleMark(p.x, p.y, selected.length == 1 && option == key ? Colors.green : Colors.red));
        }
      }
    }
    return result;
  }

  Future<void> _retry() async {
    _autoCaptureTimer?.cancel();
    setState(() { _photo = null; _readout = null; _capturing = false; _stableFrames = 0; _lastCorners = const []; _lastFrameWidth = 0; _lastFrameHeight = 0; _message = 'وجّه الكاميرا نحو ورقة الإجابة كاملة'; });
    final c = _controller;
    if (c != null && c.value.isInitialized && !c.value.isStreamingImages) {
      await c.startImageStream(_analyzeFrame);
    }
    // The frame analyzer will schedule capture only after five stable frames.
  }

  @override
  void dispose() {
    _autoCaptureTimer?.cancel();
    final c = _controller;
    if (c != null) {
      if (c.value.isStreamingImages) { c.stopImageStream().whenComplete(c.dispose); } else { c.dispose(); }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = _controller, r = _readout;
    return Scaffold(
      appBar: AppBar(
        title: const Text('المسح والتصحيح المباشر'),
        actions: [
          IconButton(
            tooltip: _flashEnabled ? 'إيقاف الفلاش' : 'تشغيل الفلاش',
            onPressed: _starting || _photo != null || r != null ? null : _toggleFlash,
            icon: Icon(_flashEnabled ? Icons.flash_on : Icons.flash_off),
          ),
        ],
      ),
      body: _starting ? const Center(child: CircularProgressIndicator())
        : r != null ? _resultView(r)
        : _photo != null ? _captureErrorView()
        : c == null || !c.value.isInitialized
          ? Center(child: Text(_message, textAlign: TextAlign.center))
          : Stack(fit: StackFit.expand, children: [
              CameraPreview(c),
              IgnorePointer(child: Stack(children: [
                Positioned.fill(child: Container(margin: const EdgeInsets.all(22), decoration: BoxDecoration(
                  border: Border.all(color: _cornersFound ? Colors.greenAccent : Colors.white70, width: 2),
                  borderRadius: BorderRadius.circular(18),
                ))),
                for (final position in const [Alignment.topLeft, Alignment.topRight, Alignment.bottomRight, Alignment.bottomLeft])
                  Align(alignment: position, child: Container(
                    margin: const EdgeInsets.all(22), width: 58, height: 58,
                    decoration: BoxDecoration(
                      border: Border.all(color: _cornersFound ? Colors.greenAccent : Colors.blueAccent, width: 3),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Center(child: Container(width: 9, height: 9, decoration: BoxDecoration(
                      color: _cornersFound ? Colors.greenAccent : Colors.blueAccent,
                      border: Border.all(color: Colors.white, width: 1),
                    ))),
                  )),
              ])),
              Positioned(left: 18, right: 18, bottom: 94, child: Container(
                padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.black.withOpacity(.72), borderRadius: BorderRadius.circular(14)),
                child: Text(_message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 15)),
              )),
              Positioned(left: 0, right: 0, bottom: 22, child: Center(
                child: FilledButton.icon(
                  onPressed: _capturing || _starting ? null : _captureAndAnalyze,
                  icon: const Icon(Icons.camera_alt),
                  label: Text(_capturing ? 'جارٍ التصوير والتصحيح…' : 'التقاط الورقة وتصحيحها'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                    backgroundColor: Colors.green.shade700,
                    foregroundColor: Colors.white,
                  ),
                ),
              )),
            ]),
    );
  }

  Widget _legendDot(Color color, String label) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(width: 12, height: 12, decoration: BoxDecoration(
        shape: BoxShape.circle, color: color.withOpacity(.25),
        border: Border.all(color: color, width: 2),
      )),
      const SizedBox(width: 5),
      Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
    ],
  );

  Widget _resultView(OmrReadout r) {
    final correct = List<int>.generate(r.displayedMarkedOptions.length, (q) => q)
      .where((q) => r.displayedMarkedOptions[q].length == 1 && q < r.variantAnswerKey.length && r.displayedMarkedOptions[q].first == r.variantAnswerKey[q]).length;
    return SafeArea(
      top: false,
      bottom: true,
      child: Column(children: [
      Expanded(child: Center(child: AspectRatio(aspectRatio: OmrSheetService.pageWidth / OmrSheetService.pageHeight,
        child: Stack(fit: StackFit.expand, children: [
          Image.memory(r.warpedImageBytes!, fit: BoxFit.fill),
          CustomPaint(painter: _BubbleMarkPainter(_marks(r))),
        ]),
      ))),
      Padding(padding: const EdgeInsets.fromLTRB(8, 5, 8, 2), child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          _legendDot(Colors.green, 'إجابة صحيحة'),
          const SizedBox(width: 14),
          _legendDot(Colors.red, 'إجابة خاطئة أو مزدوجة'),
        ],
      )),
      Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5), child: Text(
        'الطالب: ${r.studentName.isEmpty ? "غير مقروء" : r.studentName}  |  النموذج: ${r.variantCode}\\nالصحيح: $correct من ${widget.exam.questionCount}  |  الفارغ: ${r.blankQuestions.length}  |  المكرر: ${r.ambiguousQuestions.length}',
        textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600))),
      Padding(padding: const EdgeInsets.fromLTRB(12, 4, 12, 12), child: Row(children: [
        Expanded(child: OutlinedButton.icon(onPressed: _retry, icon: const Icon(Icons.refresh), label: const Text('إعادة التصوير'))),
        const SizedBox(width: 10),
        Expanded(child: FilledButton.icon(onPressed: () => Navigator.of(context).pop<LiveScanCapture>(LiveScanCapture(photo: _photo!, readout: r)), icon: const Icon(Icons.check), label: const Text('حفظ النتيجة'))),
      ])),
    ]),
    );
  }
}

class _BubbleMark {
  const _BubbleMark(this.x, this.y, this.color);
  final double x, y;
  final Color color;
}
class _BubbleMarkPainter extends CustomPainter {
  _BubbleMarkPainter(this.marks);
  final List<_BubbleMark> marks;
  @override
  void paint(Canvas canvas, Size size) {
    final radius = 10.5 * size.width / OmrSheetService.pageWidth;
    for (final m in marks) {
      final center = Offset(m.x * size.width, m.y * size.height);
      canvas.drawCircle(center, radius, Paint()..color = m.color.withOpacity(.38));
      canvas.drawCircle(center, radius, Paint()..color = m.color..style = PaintingStyle.stroke..strokeWidth = 3.5);
    }
  }
  @override
  bool shouldRepaint(covariant _BubbleMarkPainter oldDelegate) => true;
}
