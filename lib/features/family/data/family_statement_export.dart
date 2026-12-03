import '../../../core/l10n/l10n_x.dart';
import '../../../core/utils/phone.dart';
import '../../reports/data/pdf_renderer.dart';
import '../../settings/application/settings_controller.dart';
import '../domain/family_models.dart';
import '../presentation/family_labels.dart';

/// One person's money in of one kind within a month.
typedef MoneyInLine = ({String memberId, FamilyEntryKind kind, int paise});

/// The month's money in, summed by person (in the statement's person
/// order) and kind.
List<MoneyInLine> moneyInLines(MonthStatement s) {
  final sums = <(String, FamilyEntryKind), int>{};
  for (final e in s.entries.where((e) => e.kind.isMoneyIn)) {
    sums.update(
      (e.memberId, e.kind),
      (v) => v + e.amountPaise,
      ifAbsent: () => e.amountPaise,
    );
  }
  return [
    for (final p in s.byPerson)
      for (final k in FamilyEntryKind.moneyIn)
        if (sums[(p.memberId, k)] case final paise?)
          (memberId: p.memberId, kind: k, paise: paise),
  ];
}

/// The month's money out by category name (in [languageCode]), largest
/// first.
List<(String, int)> moneyOutByCategory(MonthStatement s, String languageCode) {
  final sums = <String, int>{};
  for (final e in s.entries.where((e) => !e.kind.isMoneyIn)) {
    final name = e.categoryLabel(languageCode) ?? '—';
    sums.update(name, (v) => v + e.amountPaise, ifAbsent: () => e.amountPaise);
  }
  return [for (final x in sums.entries) (x.key, x.value)]
    ..sort((a, b) => b.$2.compareTo(a.$2));
}

/// The line that frames the month's totals in the WhatsApp text: short
/// enough to stay on one line on a narrow phone.
const statementRule = '━━━━━━━━━━━━━━';

/// Short statement for WhatsApp: the month's totals, then one block per
/// person. WhatsApp shows `*text*` in bold and `_text_` in italics.
String familyStatementText(
  AppLocalizations l,
  Formatters fmt, {
  required String familyName,
  required MonthStatement s,
  required String Function(String memberId) name,
}) {
  final month = fmt.monthYear(DateTime(s.year, s.month));
  return [
    '🏠 *$familyName — $month*',
    '📒 _${l.familyStatementTitle}_',
    statementRule,
    '📂 ${l.familyOpening}: ${fmt.money(s.openingPaise)}',
    '💰 ${l.familyMoneyIn}: *${fmt.money(s.moneyInPaise)}*',
    '💸 ${l.familyMoneyOut}: *${fmt.money(s.moneyOutPaise)}*',
    '🏦 ${l.familyClosing}: *${fmt.money(s.closingPaise)}*',
    statementRule,
    if (s.personBalances.isNotEmpty) ...[
      '',
      '👥 *${l.familyByPerson}*',
      for (final p in s.personBalances) ...[
        '',
        '👤 *${name(p.memberId)}*',
        if (p.openingPaise != 0)
          '├ 📂 ${l.familyOpening}: ${fmt.money(p.openingPaise)}',
        '├ 💰 ${l.familyMoneyIn}: ${fmt.money(p.moneyInPaise)}',
        '├ 💸 ${l.familyMoneyOut}: ${fmt.money(p.paidPaise)}',
        // Paid more than they put in: the app shows this in red.
        '└ ${p.availablePaise < 0 ? '⚠️' : '✅'} '
            '${l.familyAvailable}: *${fmt.money(p.availablePaise)}*',
      ],
    ],
  ].join('\n');
}

/// The full statement as a printable document (PDF).
ReportDocument familyStatementDocument(
  AppLocalizations l,
  Formatters fmt, {
  required String familyName,
  required MonthStatement s,
  required String Function(String memberId) name,
}) {
  final month = fmt.monthYear(DateTime(s.year, s.month));
  // A balance is red only when it is below zero.
  AmountTone balance(int paise) =>
      paise < 0 ? AmountTone.moneyOut : AmountTone.plain;
  final people = s.personBalances;
  return ReportDocument(
    title: '$familyName — $month',
    subtitle: l.familyStatementTitle,
    footer: l.generatedOn(fmt.dateTime(DateTime.now())),
    pageLabel: (page, total) => l.pageOf(page, total),
    blocks: [
      KeyValueBlock(
        [
          (l.familyOpening, fmt.money(s.openingPaise)),
          (l.familyMoneyInCredit, fmt.money(s.moneyInPaise)),
          (l.familyMoneyOutDebit, fmt.money(s.moneyOutPaise)),
          (l.familyClosing, fmt.money(s.closingPaise)),
        ],
        toneOf: (row) => switch (row) {
          0 => balance(s.openingPaise),
          1 => AmountTone.moneyIn,
          2 => AmountTone.moneyOut,
          _ => balance(s.closingPaise),
        },
      ),
      HeadingBlock(l.familyMoneyInCredit),
      TableBlock(
        headers: [l.familyPerson, l.familyKind, l.amount],
        rows: [
          for (final x in moneyInLines(s))
            [name(x.memberId), x.kind.label(l), fmt.money(x.paise)],
        ],
        numericColumns: const {2},
        flex: const [3, 3, 2],
        toneOf: (_, column) =>
            column == 2 ? AmountTone.moneyIn : AmountTone.plain,
      ),
      HeadingBlock(l.familyMoneyOutDebit),
      TableBlock(
        headers: [l.category, l.amount],
        rows: [
          for (final (category, paise) in moneyOutByCategory(s, l.localeName))
            [category, fmt.money(paise)],
        ],
        numericColumns: const {1},
        flex: const [5, 2],
        toneOf: (_, column) =>
            column == 1 ? AmountTone.moneyOut : AmountTone.plain,
      ),
      HeadingBlock(l.familyByPerson),
      TableBlock(
        headers: [
          l.familyPerson,
          l.familyOpening,
          l.familyMoneyIn,
          l.familyPaidForHome,
          l.familyAvailable,
        ],
        rows: [
          for (final p in people)
            [
              name(p.memberId),
              fmt.money(p.openingPaise),
              fmt.money(p.moneyInPaise),
              fmt.money(p.paidPaise),
              fmt.money(p.availablePaise),
            ],
        ],
        numericColumns: const {1, 2, 3, 4},
        flex: const [3, 2, 2, 2, 2],
        toneOf: (row, column) => switch (column) {
          1 => balance(people[row].openingPaise),
          2 => AmountTone.moneyIn,
          3 => AmountTone.moneyOut,
          4 => balance(people[row].availablePaise),
          _ => AmountTone.plain,
        },
      ),
      // Every entry of the month on its own page, newest first, as in the
      // app: money in shows its kind, money out its category.
      if (s.entries.isNotEmpty) ...[
        const PageBreakBlock(),
        HeadingBlock(l.familyAllEntries),
        TableBlock(
          headers: [l.date, l.familyPerson, l.category, l.notes, l.amount],
          rows: [
            for (final e in s.entries)
              [
                fmt.dayMonth(e.date),
                name(e.memberId),
                e.title(l),
                e.note ?? '',
                '${e.kind.isMoneyIn ? '+' : '−'} ${fmt.money(e.amountPaise)}',
              ],
          ],
          numericColumns: const {4},
          flex: const [2, 3, 3, 4, 3],
          toneOf: (row, column) => column != 4
              ? AmountTone.plain
              : s.entries[row].kind.isMoneyIn
              ? AmountTone.moneyIn
              : AmountTone.moneyOut,
        ),
      ],
    ],
  );
}

/// A WhatsApp chat with [phone], with [text] ready to send. Indian 10-digit
/// numbers get the country code 91.
Uri waMeUrl(String phone, String text) {
  final normalized = PhoneNumbers.normalize(phone);
  var digits = (normalized ?? phone).replaceAll(RegExp(r'\D'), '');
  if (normalized == null && digits.length == 10) digits = '91$digits';
  return Uri.parse('https://wa.me/$digits?text=${Uri.encodeComponent(text)}');
}
