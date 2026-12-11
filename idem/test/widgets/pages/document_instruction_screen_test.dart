import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:idem/l10n/l10n.dart';
import 'package:idem/widgets/pages/document_instruction_screen.dart';
import 'package:vcmrtd/vcmrtd.dart';

Widget _app(
  DocumentType documentType, {
  VoidCallback? onStart,
  VoidCallback? onBack,
  Locale locale = const Locale('en'),
}) => MaterialApp(
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  locale: locale,
  home: DocumentInstructionScreen(
    documentType: documentType,
    onStart: onStart ?? () {},
    onBack: onBack ?? () {},
    stepNumber: 1,
    totalSteps: 3,
  ),
);

void main() {
  group('DocumentInstructionScreen', () {
    for (final (type, topBar, title, image) in [
      (
        DocumentType.identityCard,
        'Scan ID card',
        'Turn your ID card over',
        'The back of an ID card. The three lines at the bottom are highlighted.',
      ),
      (
        DocumentType.residencePermit,
        'Scan residence permit',
        'Turn your residence permit over',
        'The back of a residence permit. The three lines at the bottom are highlighted.',
      ),
    ]) {
      testWidgets('${type.name}: the back, with its three lines', (tester) async {
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(_app(type));

        expect(find.text(topBar), findsOneWidget);
        expect(find.text('Step 1 of 3'), findsOneWidget);
        expect(find.text(title), findsOneWidget);
        expect(
          find.text(
            'The camera reads the three lines of letters, numbers and < signs on the back. Lay the card flat and '
            'make sure the whole back is in view.',
          ),
          findsOneWidget,
        );
        expect(find.text('Keep the card out of direct lamplight, so it reflects less.'), findsOneWidget);
        expect(find.bySemanticsLabel(image), findsOneWidget);
        semantics.dispose();
      });
    }

    testWidgets('passport: open at the photo page, with its two lines', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_app(DocumentType.passport));

      expect(find.text('Scan passport'), findsOneWidget);
      expect(find.text('Open your passport at the page with your photo'), findsOneWidget);
      expect(
        find.text(
          'The camera reads the two lines of letters, numbers and < signs at the bottom of that page. Lay the '
          'passport open and flat and make sure the whole page is in view.',
        ),
        findsOneWidget,
      );
      expect(find.text('Keep the passport out of direct lamplight, so it reflects less.'), findsOneWidget);
      expect(
        find.bySemanticsLabel(
          'An open passport at the page with the photo, with the photo on the left. The two lines at the bottom are '
          'highlighted.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('card'), findsNothing);
      semantics.dispose();
    });

    testWidgets('drivingLicence: the front, with its one line, and nothing about the back', (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_app(DocumentType.drivingLicence));

      expect(find.text('Scan driving licence'), findsOneWidget);
      expect(find.text('Use the front of your driving licence'), findsOneWidget);
      expect(
        find.text(
          'The camera reads the line of letters, numbers and < signs at the bottom of the front. Lay the licence '
          'flat and make sure the whole front is in view.',
        ),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('The front of a driving licence, with the photo. The line at the bottom is highlighted.'),
        findsOneWidget,
      );
      expect(find.textContaining('back'), findsNothing);
      semantics.dispose();
    });

    testWidgets('the texts are in Dutch for nl', (tester) async {
      await tester.pumpWidget(_app(DocumentType.identityCard, locale: const Locale('nl')));

      expect(find.text('Draai je identiteitskaart om'), findsOneWidget);
      expect(find.textContaining('de hele achterkant in beeld'), findsOneWidget);
      expect(find.text('Houd de kaart uit het directe licht van een lamp, dan weerkaatst hij minder.'), findsOneWidget);
      expect(find.text('Starten'), findsOneWidget);

      await tester.pumpWidget(_app(DocumentType.drivingLicence, locale: const Locale('nl')));

      expect(find.text('Gebruik de voorkant van je rijbewijs'), findsOneWidget);
      expect(find.textContaining('de hele voorkant in beeld'), findsOneWidget);
      expect(find.textContaining('achterkant'), findsNothing);

      await tester.pumpWidget(_app(DocumentType.passport, locale: const Locale('nl')));

      expect(find.text('Open je paspoort op de pagina met je pasfoto'), findsOneWidget);
      expect(find.textContaining('de hele pagina in beeld'), findsOneWidget);
      expect(
        find.text('Houd het paspoort uit het directe licht van een lamp, dan weerkaatst het minder.'),
        findsOneWidget,
      );
    });

    testWidgets('Start opens the camera and back leaves', (tester) async {
      var started = 0;
      var backs = 0;
      await tester.pumpWidget(_app(DocumentType.identityCard, onStart: () => started++, onBack: () => backs++));

      await tester.tap(find.text('Start'));
      expect((started, backs), (1, 0));

      await tester.tap(find.byTooltip('Back'));
      expect((started, backs), (1, 1));
    });

    testWidgets('fits a small phone at a large font size', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await tester.pumpWidget(_app(DocumentType.drivingLicence));

      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Start'));
    });
  });
}
