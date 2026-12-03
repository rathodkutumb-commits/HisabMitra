import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hisabmitra/app/app.dart';
import 'package:hisabmitra/app/router/app_router.dart';
import 'package:hisabmitra/app/router/routes.dart';
import 'package:hisabmitra/core/database/app_database.dart';
import 'package:hisabmitra/core/providers.dart';
import 'package:hisabmitra/core/widgets/common_widgets.dart';
import 'package:hisabmitra/features/groups/data/group_repository.dart';
import 'package:hisabmitra/features/groups/domain/group_models.dart';
import 'package:hisabmitra/features/groups/domain/split_calculator.dart';
import 'package:hisabmitra/features/settings/domain/app_preferences.dart';

import '../helpers/app_harness.dart';

void main() {
  /// Opens "Goa Trip" (Hemang, Rahul Patel, Priya) after [expenses] are
  /// saved; each is (payer's name, paise).
  Future<GroupDetail> openGoaTrip(
    WidgetTester tester,
    List<(String, int)> expenses,
  ) async {
    final db = await pumpHisabMitra(
      tester,
      prefs: AppPreferences.fromMap(const {})
          .copyWith(onboardingComplete: true),
    );
    final repo = GroupRepository(db, const Clock(), const IdGenerator());
    final id = await repo.createGroup(
      const GroupDraft(name: 'Goa Trip', groupType: GroupType.trip),
      selfName: 'Hemang',
      members: const [
        MemberDraft(name: 'Rahul Patel'),
        MemberDraft(name: 'Priya'),
      ],
      cloud: false,
    );
    var d = (await repo.watchGroup(id).first)!;
    for (final (payer, paise) in expenses) {
      await repo.saveExpense(
        ExpenseDraft(
          groupId: id,
          description: 'Expense',
          categoryKey: 'food',
          amountPaise: paise,
          paidByMemberId: d.members
              .firstWhere((m) => m.displayName == payer)
              .id,
          date: DateTime(2026, 11, 20),
          splitMethod: SplitMethod.equal,
          participants: [for (final m in d.members) SplitParticipant(m.id, 0)],
        ),
      );
    }
    d = (await repo.watchGroup(id).first)!;
    ProviderScope.containerOf(tester.element(find.byType(HisabMitraApp)))
        .read(routerProvider)
        .go(Routes.group(id));
    await tester.pumpAndSettle();
    return d;
  }

  String paidOf(WidgetTester tester, GroupDetail d, String name) {
    final m = d.members.firstWhere((m) => m.displayName == name);
    final chip = find.byKey(Key('group-paid-${m.id}'));
    expect(chip, findsOneWidget, reason: name);
    final amount = tester.widget<AmountText>(
      find.descendant(of: chip, matching: find.byType(AmountText)),
    );
    return '${amount.paise}';
  }

  testApp('the expenses tab shows how much each member paid', (tester) async {
    final d = await openGoaTrip(tester, [
      ('Hemang', 300000),
      ('Rahul Patel', 120000),
      ('Hemang', 60000),
    ]);

    expect(find.text('Paid by each person'), findsOneWidget);
    expect(paidOf(tester, d, 'Hemang'), '360000');
    expect(paidOf(tester, d, 'Rahul Patel'), '120000');
    // Priya paid nothing yet; she still shows, with ₹0.
    expect(paidOf(tester, d, 'Priya'), '0');
    expect(d.totalSpentPaise, 480000);

    // The Balances tab already lists paid and share per person.
    await tester.tap(find.text('Balances'));
    await tester.pumpAndSettle();
    expect(find.text('Paid by each person'), findsNothing);
  });
}
