import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:idem/l10n/l10n.dart';
import 'package:idem/services/flow_step_plan.dart';
import 'package:idem/theme/brand_theme.dart';
import 'package:idem/widgets/guided/guided_widgets.dart';
import 'package:vcmrtd/vcmrtd.dart';

/// Before the MRZ camera: a drawing of the side the camera reads, in a camera
/// frame with the lines it reads highlighted, and how to hold the document.
/// An ID card and a residence permit are read on their back (three lines), a
/// driving licence on its front (one line, under the photo), and a passport
/// open at its photo page (two lines, at the bottom of that page).
///
/// [onStart] opens the camera, [onBack] leaves the step.
class DocumentInstructionScreen extends StatelessWidget {
  const DocumentInstructionScreen({
    super.key,
    required this.documentType,
    required this.onStart,
    required this.onBack,
    this.stepNumber = FlowStepPlan.defaultDocumentCaptureStep,
    this.totalSteps = FlowStepPlan.defaultTotalSteps,
  });

  final DocumentType documentType;
  final VoidCallback onStart;
  final VoidCallback onBack;

  /// Step badge numbers; the camera that follows shows the same ones.
  final int stepNumber;
  final int totalSteps;

  @override
  Widget build(BuildContext context) {
    final g = context.guided;
    final l10n = context.l10n;
    final type = documentType.name;
    return GuidedStatusBar(
      backdrop: Backdrop.light,
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GuidedTopBar(
                leading: GuidedRoundButton(icon: Icons.chevron_left, tooltip: l10n.docBack, onPressed: onBack),
                center: GuidedTopBarTitle(l10n.proofingScanDocument(type)),
              ),
              GuidedStepBar(step: stepNumber, total: totalSteps),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 32, 20, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        image: true,
                        label: l10n.scanInstructionImage(type),
                        child: ExcludeSemantics(child: _DocumentSideIllustration(documentType: documentType)),
                      ),
                      const SizedBox(height: 28),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            GuidedStepLabel(step: stepNumber, total: totalSteps),
                            const SizedBox(height: 12),
                            GuidedHeading(l10n.scanInstructionTitle(type), style: g.heading(26)),
                            const SizedBox(height: 12),
                            Text(
                              l10n.scanInstructionBody(type),
                              style: TextStyle(fontSize: 16, height: 1.5, color: g.bodyText),
                            ),
                            const SizedBox(height: 22),
                            GuidedTipRow(icon: Icons.lightbulb_outline, text: l10n.scanInstructionTip(type)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: guidedBottomButtonPadding,
                child: GuidedButton(label: l10n.scanInstructionStart, onPressed: onStart),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The side of [documentType] the camera reads, lying in the camera's frame.
class _DocumentSideIllustration extends StatelessWidget {
  const _DocumentSideIllustration({required this.documentType});

  static const size = Size(350, 230);
  static const radius = 24.0;

  final DocumentType documentType;

  @override
  Widget build(BuildContext context) {
    final g = context.guided;
    return AspectRatio(
      aspectRatio: size.aspectRatio,
      child: DecoratedBox(
        decoration: BoxDecoration(color: g.actionTint, borderRadius: BorderRadius.circular(radius)),
        child: CustomPaint(
          painter: _DocumentSidePainter(side: _DocumentSide.of(documentType), style: g),
        ),
      ),
    );
  }
}

/// What the drawn side shows: the photo or not, and how many lines the
/// camera reads along its bottom.
enum _DocumentSide {
  /// An ID card's or residence permit's back (ICAO TD1).
  cardBack(portrait: false, mrzLines: 3),

  /// A driving licence's front, with its one-line MRZ.
  licenceFront(portrait: true, mrzLines: 1),

  /// A passport's photo page (ICAO TD3), the passport lying open at it.
  passportPhotoPage(portrait: true, mrzLines: 2);

  const _DocumentSide({required this.portrait, required this.mrzLines});

  final bool portrait;
  final int mrzLines;

  static _DocumentSide of(DocumentType type) => switch (type) {
    DocumentType.passport => passportPhotoPage,
    DocumentType.identityCard || DocumentType.residencePermit => cardBack,
    DocumentType.drivingLicence => licenceFront,
  };
}

/// Draws the side the camera reads in the camera's frame corners, the zone
/// it reads marked the way the camera screen marks it (see
/// [GuidedScanFramePainter]): an ID-1 card, or a passport lying open at its
/// photo page, the page above it cut off. Laid out on
/// [_DocumentSideIllustration.size] and scaled to the box it gets.
class _DocumentSidePainter extends CustomPainter {
  _DocumentSidePainter({required this.side, required this.style});

  final _DocumentSide side;
  final GuidedStyle style;

  static const _cardRatio = 1.586; // ISO/IEC 7810 ID-1
  static const _cardWidth = 228.0;
  static const _pageRatio = 125 / 88; // ISO/IEC 7810 ID-3, a passport page
  static const _pageWidth = 210.0;
  static const _coverMargin = 4.0;
  static const _frameGap = 14.0;
  static const _cornerLength = 28.0;
  static const _cornerRadius = 16.0;

  @override
  void paint(Canvas canvas, Size size) {
    // The page above a passport's photo page runs off the top.
    canvas.clipRRect(
      RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(_DocumentSideIllustration.radius)),
    );
    final design = _DocumentSideIllustration.size;
    final scale = math.min(size.width / design.width, size.height / design.height);
    canvas.translate((size.width - design.width * scale) / 2, (size.height - design.height * scale) / 2);
    canvas.scale(scale);

    if (side == _DocumentSide.passportPhotoPage) {
      _paintOpenPassport(canvas, design);
      return;
    }
    final card = Rect.fromCenter(
      center: design.center(Offset.zero),
      width: _cardWidth,
      height: _cardWidth / _cardRatio,
    );
    _paintCorners(canvas, card.inflate(_frameGap));
    _paintCard(canvas, card);
    if (side.portrait) {
      final photo = Rect.fromLTWH(
        card.left + card.width * 0.06,
        card.top + card.height * 0.12,
        card.width * 0.26,
        card.height * 0.5,
      );
      _paintPortrait(canvas, photo);
      _paintTextLines(
        canvas,
        Rect.fromLTWH(photo.right + card.width * 0.06, photo.top, card.width * 0.56, photo.height),
        lines: 5,
      );
    } else {
      _paintTextLines(
        canvas,
        Rect.fromLTWH(
          card.left + card.width * 0.07,
          card.top + card.height * 0.12,
          card.width * 0.55,
          card.height * 0.3,
        ),
        lines: 3,
      );
    }
    _paintMrz(canvas, card);
  }

  /// A passport open at its photo page and turned to read it: the photo page
  /// below the spine, whole and in the frame, the page facing it above,
  /// running off the top.
  void _paintOpenPassport(Canvas canvas, Size design) {
    final pageHeight = _pageWidth / _pageRatio;
    final page = Rect.fromLTWH(
      (design.width - _pageWidth) / 2,
      design.height - _frameGap - _coverMargin - 9 - pageHeight,
      _pageWidth,
      pageHeight,
    );
    final facing = page.shift(Offset(0, -pageHeight));

    // The cover, showing around the two pages.
    final cover = RRect.fromRectAndRadius(
      Rect.fromLTRB(facing.left, facing.top, page.right, page.bottom).inflate(_coverMargin),
      const Radius.circular(12),
    );
    canvas.drawRRect(
      cover.shift(const Offset(0, 6)),
      Paint()
        ..color = style.ink.withValues(alpha: 0.12)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    canvas.drawRRect(cover, Paint()..color = style.placeholder);

    for (final (rect, corners) in [
      (facing, const BorderRadius.vertical(top: Radius.circular(8))),
      (page, const BorderRadius.vertical(bottom: Radius.circular(8))),
    ]) {
      canvas.drawRRect(corners.toRRect(rect), Paint()..color = Colors.white);
    }

    // The spine: the pages curve into it.
    final spine = page.top;
    canvas.drawRect(
      Rect.fromLTRB(page.left, spine - 8, page.right, spine + 8),
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [style.ink.withValues(alpha: 0), style.ink.withValues(alpha: 0.1), style.ink.withValues(alpha: 0)],
        ).createShader(Rect.fromLTRB(page.left, spine - 8, page.right, spine + 8)),
    );
    canvas.drawLine(
      Offset(page.left, spine),
      Offset(page.right, spine),
      Paint()
        ..color = style.border
        ..strokeWidth = 1.5,
    );

    // A few faint lines on the facing page.
    _paintTextLines(
      canvas,
      Rect.fromLTWH(facing.left + facing.width * 0.08, facing.bottom - facing.height * 0.34, facing.width * 0.5, 30),
      lines: 2,
      color: style.neutralTile,
    );

    // The photo page: the photo on the left, the details beside it, the two
    // lines the camera reads across the bottom.
    final photo = Rect.fromLTWH(
      page.left + page.width * 0.05,
      page.top + page.height * 0.08,
      page.width * 0.3,
      page.height * 0.54,
    );
    _paintPortrait(canvas, photo);
    _paintTextLines(
      canvas,
      Rect.fromLTWH(photo.right + page.width * 0.06, photo.top, page.width * 0.54, photo.height),
      lines: 5,
    );
    _paintMrz(canvas, page);

    _paintCorners(canvas, page.inflate(_frameGap));
  }

  void _paintCorners(Canvas canvas, Rect frame) {
    final paint = Paint()
      ..color = style.ink
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    const r = Radius.circular(_cornerRadius);
    final l = frame.left, t = frame.top, rt = frame.right, b = frame.bottom;
    canvas.drawPath(
      Path()
        ..moveTo(l, t + _cornerLength)
        ..lineTo(l, t + _cornerRadius)
        ..arcToPoint(Offset(l + _cornerRadius, t), radius: r)
        ..lineTo(l + _cornerLength, t)
        ..moveTo(rt - _cornerLength, t)
        ..lineTo(rt - _cornerRadius, t)
        ..arcToPoint(Offset(rt, t + _cornerRadius), radius: r)
        ..lineTo(rt, t + _cornerLength)
        ..moveTo(rt, b - _cornerLength)
        ..lineTo(rt, b - _cornerRadius)
        ..arcToPoint(Offset(rt - _cornerRadius, b), radius: r)
        ..lineTo(rt - _cornerLength, b)
        ..moveTo(l + _cornerLength, b)
        ..lineTo(l + _cornerRadius, b)
        ..arcToPoint(Offset(l, b - _cornerRadius), radius: r)
        ..lineTo(l, b - _cornerLength),
      paint,
    );
  }

  void _paintCard(Canvas canvas, Rect card) {
    final shape = RRect.fromRectAndRadius(card, const Radius.circular(12));
    canvas.drawRRect(
      shape.shift(const Offset(0, 6)),
      Paint()
        ..color = style.ink.withValues(alpha: 0.12)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 10),
    );
    canvas.drawRRect(shape, Paint()..color = Colors.white);
    canvas.drawRRect(
      shape,
      Paint()
        ..color = style.border
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  void _paintPortrait(Canvas canvas, Rect photo) {
    canvas.drawRRect(RRect.fromRectAndRadius(photo, const Radius.circular(6)), Paint()..color = style.neutralTile);
    final person = Paint()..color = style.placeholder;
    canvas.drawCircle(Offset(photo.center.dx, photo.top + photo.height * 0.38), photo.width * 0.2, person);
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(photo, const Radius.circular(6)));
    canvas.drawOval(
      Rect.fromCenter(
        center: Offset(photo.center.dx, photo.bottom),
        width: photo.width * 0.8,
        height: photo.height * 0.7,
      ),
      person,
    );
    canvas.restore();
  }

  void _paintTextLines(Canvas canvas, Rect area, {required int lines, Color? color}) {
    final paint = Paint()..color = color ?? style.border;
    final pitch = area.height / lines;
    for (var i = 0; i < lines; i++) {
      final width = area.width * (i == lines - 1 ? 0.5 : 1);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(area.left, area.top + i * pitch, width, pitch * 0.4),
          const Radius.circular(2),
        ),
        paint,
      );
    }
  }

  /// The lines the camera reads along the bottom of [card] (or a passport
  /// page), in the zone the camera screen highlights.
  void _paintMrz(Canvas canvas, Rect card) {
    const pitch = 15.0;
    const lineHeight = 6.0;
    final lines = side.mrzLines;
    final zone = Rect.fromLTRB(
      card.left + card.width * 0.05,
      card.bottom - card.height * 0.08 - pitch * lines - 8,
      card.right - card.width * 0.05,
      card.bottom - card.height * 0.08,
    );
    final mrz = Paint()..color = style.slate;
    for (var i = 0; i < lines; i++) {
      final top = zone.top + 4 + i * pitch + (pitch - lineHeight) / 2;
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(zone.left + 8, top, zone.right - 8, top + lineHeight),
          const Radius.circular(1.5),
        ),
        mrz,
      );
    }
    final highlight = RRect.fromRectAndRadius(zone, const Radius.circular(8));
    canvas.drawRRect(highlight, Paint()..color = style.action.withValues(alpha: 0.12));
    canvas.drawRRect(
      highlight,
      Paint()
        ..color = style.action
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_DocumentSidePainter old) => old.side != side || old.style != style;
}
