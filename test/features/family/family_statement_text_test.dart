import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hisabmitra/features/family/data/family_statement_export.dart';
import 'package:hisabmitra/features/family/domain/family_models.dart';
import 'package:hisabmitra/features/family/domain/passbook.dart';
import 'package:hisabmitra/features/reports/data/pdf_renderer.dart';
import 'package:hisabmitra/features/settings/application/settings_controller.dart';
import 'package:hisabmitra/features/settings/domain/app_preferences.dart';
import 'package:hisabmitra/l10n/app_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
    await initializeDateFormatting('gu');
  });

  FamilyEntry e(
    String id,
    String member,
    FamilyEntryKind kind,
    int paise,
    int day, {
    String? category,
  }) => FamilyEntry(
    id: id,
    memberId: member,
    kind: kind,
    amountPaise: paise,
    date: DateTime(2026, 11, day),
    categoryId: category == null ? null : 'cat_$category',
    categoryName: category,
    categoryNameGu: category == 'Rent' ? 'ભાડું' : null,
  );

  // The Task 3 fixture: November 2026 at Home.
  final entries = [
    e('1', 'you', FamilyEntryKind.salary, 6000000, 1),
    e('2', 'rahul', FamilyEntryKind.salary, 3500000, 1),
    e('3', 'you', FamilyEntryKind.extraIncome, 500000, 10),
    e('4', 'rahul', FamilyEntryKind.contribution, 1000000, 12),
    e('5', 'you', FamilyEntryKind.expense, 5200000, 5, category: 'Rent'),
    e('6', 'rahul', FamilyEntryKind.expense, 2650000, 20, category: 'Food'),
  ];
  MonthStatement at(int month) => passbookMonth(
    startingBalancePaise: 1200000,
    entries: entries,
    memberOrder: const ['you', 'rahul'],
    year: 2026,
    month: month,
  );
  final november = at(11);
  String name(String id) => id == 'you' ? 'You' : 'Rahul Patel';

  String text(String language, {MonthStatement? s}) => familyStatementText(
    lookupAppLocalizations(Locale(language)),
    Formatters(
      AppPreferences.fromMap(const {}).copyWith(languageCode: language),
    ),
    familyName: 'Home',
    s: s ?? november,
    name: name,
  );

  test('the WhatsApp text adds up in English', () {
    expect(text('en'), '''
🏠 *Home — November 2026*
📒 _Family hisab statement_
$statementRule
📂 Opening balance: ₹12,000.00
💰 Money in: *₹1,10,000.00*
💸 Money out: *₹78,500.00*
🏦 Closing balance: *₹43,500.00*
$statementRule

👥 *By person*

👤 *You*
├ 💰 Money in: ₹65,000.00
├ 💸 Money out: ₹52,000.00
└ ✅ Available: *₹13,000.00*

👤 *Rahul Patel*
├ 💰 Money in: ₹45,000.00
├ 💸 Money out: ₹26,500.00
└ ✅ Available: *₹18,500.00*''');
  });

  test('the next month carries what each person has left', () {
    final lines = text('en', s: at(12)).split('\n');
    expect(
      lines,
      containsAllInOrder([
        '👤 *You*',
        '├ 📂 Opening balance: ₹13,000.00',
        '├ 💰 Money in: ₹0.00',
        '├ 💸 Money out: ₹0.00',
        '└ ✅ Available: *₹13,000.00*',
        '👤 *Rahul Patel*',
        '├ 📂 Opening balance: ₹18,500.00',
      ]),
    );
    expect(
      text('gu', s: at(12)).split('\n'),
      containsAllInOrder([
        '👤 *You*',
        '├ 📂 ઉઘડતી સિલક: ₹13,000.00',
        '└ ✅ બાકી રહ્યા: *₹13,000.00*',
      ]),
    );
  });

  test('someone who paid more than they put in gets a warning', () {
    final s = passbookMonth(
      startingBalancePaise: 0,
      entries: [
        e('1', 'you', FamilyEntryKind.salary, 100000, 1),
        e('2', 'you', FamilyEntryKind.expense, 150000, 2, category: 'Food'),
      ],
      memberOrder: const ['you'],
      year: 2026,
      month: 11,
    );
    final last = text('en', s: s).split('\n').last;
    expect(last, startsWith('└ ⚠️ Available: *'));
    expect(last, contains('500.00'));
  });

  test('the WhatsApp text in Gujarati', () {
    final lines = text('gu').split('\n');
    expect(lines.first, startsWith('🏠 *Home — '));
    expect(
      lines,
      containsAllInOrder([
        '📒 _પરિવારના હિસાબનું સ્ટેટમેન્ટ_',
        statementRule,
        '📂 ઉઘડતી સિલક: ₹12,000.00',
        '💰 જમા: *₹1,10,000.00*',
        '💸 ખર્ચ: *₹78,500.00*',
        '🏦 બંધ સિલક: *₹43,500.00*',
        statementRule,
        '👥 *વ્યક્તિ મુજબ*',
        '👤 *You*',
        '├ 💰 જમા: ₹65,000.00',
        '├ 💸 ખર્ચ: ₹52,000.00',
        '└ ✅ બાકી રહ્યા: *₹13,000.00*',
      ]),
    );
  });

  test('money in is grouped by person and kind, money out by category', () {
    expect(
      [for (final x in moneyInLines(november)) (x.memberId, x.kind, x.paise)],
      [
        ('you', FamilyEntryKind.salary, 6000000),
        ('you', FamilyEntryKind.extraIncome, 500000),
        ('rahul', FamilyEntryKind.salary, 3500000),
        ('rahul', FamilyEntryKind.contribution, 1000000),
      ],
    );
    expect(moneyOutByCategory(november, 'gu'), [
      ('ભાડું', 5200000),
      ('Food', 2650000),
    ]);
  });

  test('the PDF statement has every part and fits on one page', () {
    final l = lookupAppLocalizations(const Locale('en'));
    final doc = familyStatementDocument(
      l,
      Formatters(AppPreferences.fromMap(const {})),
      familyName: 'Home',
      s: november,
      name: name,
    );
    expect(doc.title, 'Home — November 2026');
    expect(
      [for (final b in doc.blocks.whereType<HeadingBlock>()) b.text],
      ['Money in (credit)', 'Money out (debit)', 'By person', 'All entries'],
    );
    final tables = doc.blocks.whereType<TableBlock>().toList();
    final byPerson = tables[2];
    expect(byPerson.headers, [
      'Person',
      'Opening balance',
      'Money in',
      'Paid for home',
      'Available',
    ]);
    expect(byPerson.rows, [
      ['You', '₹0.00', '₹65,000.00', '₹52,000.00', '₹13,000.00'],
      ['Rahul Patel', '₹0.00', '₹45,000.00', '₹26,500.00', '₹18,500.00'],
    ]);

    // Every entry on a page of its own, newest first, with its category
    // (money out) or kind (money in).
    final all = tables[3];
    expect(all.headers, ['Date', 'Person', 'Category', 'Notes', 'Amount']);
    expect(all.rows, [
      ['Nov 20', 'Rahul Patel', 'Food', '', '− ₹26,500.00'],
      ['Nov 12', 'Rahul Patel', 'Contribution', '', '+ ₹10,000.00'],
      ['Nov 10', 'You', 'Extra income', '', '+ ₹5,000.00'],
      ['Nov 5', 'You', 'Rent', '', '− ₹52,000.00'],
      ['Nov 1', 'Rahul Patel', 'Salary', '', '+ ₹35,000.00'],
      ['Nov 1', 'You', 'Salary', '', '+ ₹60,000.00'],
    ]);

    // Money in is green and money out red, as in the app.
    const plain = AmountTone.plain;
    const moneyIn = AmountTone.moneyIn;
    const moneyOut = AmountTone.moneyOut;
    final summary = doc.blocks.whereType<KeyValueBlock>().single;
    expect([for (var r = 0; r < 4; r++) summary.toneOf!(r)], [
      plain,
      moneyIn,
      moneyOut,
      plain,
    ]);
    expect([for (var c = 0; c < 3; c++) tables[0].toneOf!(0, c)], [
      plain,
      plain,
      moneyIn,
    ]);
    expect(tables[1].toneOf!(0, 1), moneyOut);
    expect([for (var c = 0; c < 5; c++) byPerson.toneOf!(0, c)], [
      plain,
      plain,
      moneyIn,
      moneyOut,
      plain,
    ]);
    expect(
      [for (var r = 0; r < all.rows.length; r++) all.toneOf!(r, 4)],
      [moneyOut, moneyIn, moneyIn, moneyOut, moneyIn, moneyIn],
    );
    expect(all.toneOf!(0, 3), plain);
    expect(
      doc.blocks.indexWhere((b) => b is PageBreakBlock),
      doc.blocks.indexWhere(
            (b) => b is HeadingBlock && b.text == 'All entries',
          ) -
          1,
    );
    expect(PdfReportRenderer(fontFamily: 'Poppins').pageCount(doc), 2);
  });

  test('a balance below zero is red in the PDF', () {
    final s = passbookMonth(
      startingBalancePaise: 0,
      entries: [
        e('1', 'you', FamilyEntryKind.salary, 100000, 1),
        e('2', 'you', FamilyEntryKind.expense, 150000, 2, category: 'Food'),
      ],
      memberOrder: const ['you'],
      year: 2026,
      month: 11,
    );
    final doc = familyStatementDocument(
      lookupAppLocalizations(const Locale('en')),
      Formatters(AppPreferences.fromMap(const {})),
      familyName: 'Home',
      s: s,
      name: name,
    );
    final summary = doc.blocks.whereType<KeyValueBlock>().single;
    expect(summary.toneOf!(3), AmountTone.moneyOut);
    final byPerson = doc.blocks.whereType<TableBlock>().toList()[2];
    expect(byPerson.toneOf!(0, 4), AmountTone.moneyOut);
  });

  testWidgets('the PDF statement renders with its coloured amounts', (
    tester,
  ) async {
    final doc = familyStatementDocument(
      lookupAppLocalizations(const Locale('gu')),
      Formatters(AppPreferences.fromMap(const {}).copyWith(languageCode: 'gu')),
      familyName: 'Home',
      s: november,
      name: name,
    );
    final bytes = await tester.runAsync(
      () => PdfReportRenderer(fontFamily: 'Poppins').render(doc),
    );
    expect(ascii.decode(bytes!.sublist(0, 4)), '%PDF');
  });

  test('a month without entries has no entries page', () {
    final doc = familyStatementDocument(
      lookupAppLocalizations(const Locale('en')),
      Formatters(AppPreferences.fromMap(const {})),
      familyName: 'Home',
      s: at(12),
      name: name,
    );
    expect(doc.blocks.whereType<PageBreakBlock>(), isEmpty);
    expect(PdfReportRenderer(fontFamily: 'Poppins').pageCount(doc), 1);
  });

  test('WhatsApp links use the number in international form', () {
    expect(
      waMeUrl('+91 98000 00001', 'Hi & bye').toString(),
      'https://wa.me/919800000001?text=Hi%20%26%20bye',
    );
    expect(
      waMeUrl('9800000001', 'x').toString(),
      'https://wa.me/919800000001?text=x',
    );
    expect(
      waMeUrl('+44 20 7946 0958', 'x').toString(),
      'https://wa.me/442079460958?text=x',
    );
  });
}
