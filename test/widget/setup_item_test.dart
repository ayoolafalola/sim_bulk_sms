import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bulk_sms/app/sending_providers.dart';
import 'package:sim_bulk_sms/features/setup/setup_status.dart';
import 'package:sim_bulk_sms/features/setup/setup_widgets.dart';
import '../support/fakes.dart';

/// Android's "default app" prompt, open until the test answers it.
class _SlowMessages extends FakeMessagesService {
  _SlowMessages() : super(isDefaultApp: false);
  final answer = Completer<bool>();
  @override
  Future<bool> requestDefault() async => isDefaultApp = await answer.future;
}

void main() {
  testWidgets('a setup row that goes away while Android asks still re-checks', (t) async {
    final bg = FakeBackground(nothingGranted);
    final messages = _SlowMessages();
    final shown = ValueNotifier(true);
    late ProviderContainer container;
    late WidgetRef row;
    await t.pumpWidget(ProviderScope(
      overrides: [
        backgroundSendServiceProvider.overrideWithValue(bg),
        messagesServiceProvider.overrideWithValue(messages),
        smsServiceProvider.overrideWithValue(FakeSmsService(androidFallback, bg: bg)),
      ],
      child: Builder(builder: (context) {
        container = ProviderScope.containerOf(context);
        return ValueListenableBuilder(
          valueListenable: shown,
          builder: (_, show, __) => show
              ? Consumer(builder: (_, ref, __) {
                  row = ref;
                  return const SizedBox();
                })
              : const SizedBox(),
        );
      }),
    ));
    final before = container.read(backgroundStatusVersionProvider);
    final fixing = fixSetupItem(row, SetupItem.sms, SetupStatus.fromAndroid(nothingGranted));
    shown.value = false;
    await t.pump();
    messages.answer.complete(true);
    await fixing;
    expect(container.read(backgroundStatusVersionProvider), before + 1);
    expect(t.takeException(), isNull);
  });
}
