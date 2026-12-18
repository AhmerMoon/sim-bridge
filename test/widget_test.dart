import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:sim_bridge/main.dart';
import 'package:sim_bridge/sms_inbox.dart';
import 'package:sim_bridge/firebase_session.dart';
import 'package:sim_bridge/auth_form.dart';
import 'package:sim_bridge/bridge_cache.dart';
import 'package:sim_bridge/call_history.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'dart:convert';
import 'dart:async';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'Durable history restores across instances and stays account specific',
    () async {
      final sms = SmsMessage.fromRow({
        'id': 'sms',
        'sender': '9771',
        'message': 'Synthetic saved reply',
        'received_at': '2026-12-18T10:00:00.000Z',
        'read_at': null,
        'subscription_id': 4,
        'sim_label': 'Zong',
      });
      final call = BridgeCall.fromRow({
        'id': 'call',
        'number': '000',
        'status': 'answered',
        'started_at': '2026-12-18T10:01:00.000Z',
        'duration_seconds': 86,
        'read_at': null,
      });
      await BridgeCache().write('test@example.com', {
        'version': 1,
        'complete': true,
        'since': '2026-12-18T11:00:00.000Z',
        'sms': [sms.asRead().toRow()],
        'calls': [call.toRow()],
        'reads': [
          {'table': 'sms_events', 'id': 'sms'},
        ],
      });
      final restored = await BridgeCache().read('TEST@example.com');
      expect(restored!['complete'], true);
      expect(SmsMessage.fromRow(restored['sms'][0]).body, sms.body);
      expect(SmsMessage.fromRow(restored['sms'][0]).unread, false);
      expect(SmsMessage.fromRow(restored['sms'][0]).subscriptionId, 4);
      expect(BridgeCall.fromRow(restored['calls'][0]).status, 'answered');
      expect(restored['calls'][0]['duration_seconds'], 86);
      expect(restored['reads'][0]['id'], 'sms');
      expect(await BridgeCache().read('another@example.com'), null);
      await BridgeCache().clear('test@example.com');
      expect(await BridgeCache().read('test@example.com'), null);
    },
  );
  test('Recovered terminal call cannot regress to a stale ringing push', () {
    final row = {
      'id': 'call',
      'number': '000',
      'started_at': '2026-12-18T10:01:00Z',
      'status': 'answered',
      'duration_seconds': 86,
      'read_at': null,
    };
    final current = BridgeCall.fromRow(row).asRead();
    expect(
      preferCallUpdate(
        current,
        BridgeCall.fromRow({...row, 'status': 'ringing'}),
      ).status,
      'answered',
    );
    expect(preferCallUpdate(current, BridgeCall.fromRow(row)).unread, false);
  });
  test(
    'Firebase login persists and refreshes the session without another backend',
    () async {
      var refreshes = 0;
      final client = MockClient((request) async {
        if (request.url.host == 'securetoken.googleapis.com') {
          refreshes++;
          expect(request.body, contains('grant_type=refresh_token'));
          return http.Response(
            jsonEncode({
              'id_token': 'refreshed-session',
              'refresh_token': 'refresh-2',
            }),
            200,
          );
        }
        expect(request.url.host, 'identitytoolkit.googleapis.com');
        expect(jsonDecode(request.body)['email'], 'test@example.com');
        return http.Response(
          jsonEncode({
            'idToken': 'firebase-session',
            'refreshToken': 'refresh-1',
            'email': 'test@example.com',
          }),
          200,
        );
      });
      await http.runWithClient(() async {
        final session = FirebaseSession(apiKey: 'project-key');
        await session.authenticate('test@example.com', 'test-password');
        expect(session.signedIn, true);
        expect(await session.token(), 'firebase-session');
        session.dispose();
        final restored = FirebaseSession(apiKey: 'project-key');
        await restored.initialize();
        expect(await restored.token(), 'firebase-session');
        expect(
          await Future.wait([
            restored.token(forceRefresh: true),
            restored.token(forceRefresh: true),
          ]),
          ['refreshed-session', 'refreshed-session'],
        );
        expect(refreshes, 1);
        await restored.signOut();
        expect(restored.signedIn, false);
        restored.dispose();
      }, () => client);
    },
  );

  testWidgets('Shows setup feedback when the APK URL is missing', (
    tester,
  ) async {
    await tester.pumpWidget(const SimBridgeApp());
    await tester.pumpAndSettle();

    expect(find.text('Sim Bridge'), findsOneWidget);
    expect(find.text('Build the APK with BRIDGE_URL set.'), findsOneWidget);
  });

  testWidgets(
    'Groups SMS by sender and shows original text in the conversation',
    (tester) async {
      final latest = SmsMessage(
        id: 'recent',
        sender: '+923001234567',
        contactName: 'Ayesha',
        body: 'Meet at 7:30 😊',
        receivedAt: DateTime(2026, 12, 12, 19, 30),
        unread: true,
      );
      final earlier = SmsMessage(
        id: 'earlier',
        sender: latest.sender,
        body: 'See you soon!',
        receivedAt: DateTime(2026, 12, 12, 18, 30),
        unread: false,
      );
      final seen = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: SmsInbox(
                messages: [latest, earlier],
                loading: false,
                hasMore: false,
                onOpen: (message) {
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SmsConversation(
                        preview: message,
                        fetchPage: (_) async => [latest, earlier],
                        markSeen: (ids) async {
                          seen.addAll(ids);
                        },
                      ),
                    ),
                  );
                },
                onRefresh: () async {},
                onMore: null,
              ),
            ),
          ),
        ),
      );
      expect(find.text('Ayesha'), findsOneWidget);
      expect(find.text('1'), findsOneWidget);
      expect(find.text('1 unread'), findsNothing);
      expect(find.text('See you soon!'), findsNothing);
      await tester.tap(find.text('Ayesha'));
      await tester.pumpAndSettle();
      expect(find.text('+923001234567'), findsOneWidget);
      expect(find.text('Meet at 7:30 😊'), findsOneWidget);
      expect(find.text('See you soon!'), findsOneWidget);
      expect(seen, ['recent']);
    },
  );

  testWidgets(
    'SMS composer retries an uncertain request with the same ID and shows real status',
    (tester) async {
      final incoming = SmsMessage(
        id: 'inbound',
        sender: '+923001234567',
        body: 'Hello',
        receivedAt: DateTime.now().subtract(const Duration(minutes: 1)),
        unread: false,
      );
      final rows = <SmsMessage>[incoming];
      final sentSims = <int?>[];
      final ids = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: incoming,
            fetchPage: (_) async => rows.toList(),
            markSeen: (_) async {},
            sendingSims: const [
              SmsSendingSim(id: 2, label: 'Jazz'),
              SmsSendingSim(id: 4, label: 'Zong'),
            ],
            initialSendingSim: 4,
            sendMessage: (text, id, subscriptionId) async {
              sentSims.add(subscriptionId);
              ids.add(id);
              if (rows.length == 1) {
                rows.insert(
                  0,
                  SmsMessage(
                    id: id,
                    sender: incoming.sender,
                    body: text,
                    receivedAt: DateTime.now(),
                    unread: false,
                    outgoing: true,
                    sendStatus: 'queued',
                  ),
                );
                throw const FormatException('Connection interrupted.');
              }
              return rows.first;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Reply from iPhone');
      await tester.pump();
      await tester.tap(find.byTooltip('Send SMS'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Retry same request'), findsOneWidget);
      expect(
        tester
            .widget<DropdownButton<int>>(find.byType(DropdownButton<int>))
            .onChanged,
        isNull,
      );
      await tester.tap(find.byTooltip('Retry same request'));
      await tester.pumpAndSettle();
      expect(ids.length, 2);
      expect(ids[0], ids[1]);
      expect(sentSims, [4, 4]);
      expect(find.text('Reply from iPhone'), findsOneWidget);
      expect(find.textContaining(' · Queued'), findsOneWidget);
      final queued = rows.first;
      rows[0] = SmsMessage(
        id: queued.id,
        sender: queued.sender,
        body: queued.body,
        receivedAt: queued.receivedAt,
        unread: false,
        outgoing: true,
        sendStatus: 'sent',
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      expect(find.textContaining(' · Sent'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'Cached chat opens without fetching and new events refresh silently',
    (tester) async {
      final changes = ValueNotifier<int>(0);
      final first = SmsMessage(
        id: 'cached',
        sender: 'TEST',
        body: 'Already loaded',
        receivedAt: DateTime.now(),
        unread: false,
      );
      final latest = SmsMessage(
        id: 'new',
        sender: 'TEST',
        body: 'New incoming message',
        receivedAt: DateTime.now(),
        unread: true,
      );
      var fetches = 0;
      var fail = false;
      final read = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: first,
            initialMessages: [first],
            changes: changes,
            fetchPage: (_) async {
              fetches++;
              if (fail) throw Exception('offline');
              return [latest, first];
            },
            markSeen: (ids) async => read.addAll(ids),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(fetches, 0);
      expect(find.text('Already loaded'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      changes.value++;
      await tester.pumpAndSettle();
      expect(fetches, 1);
      expect(find.text('New incoming message'), findsOneWidget);
      expect(read, ['new']);
      fail = true;
      changes.value++;
      await tester.pumpAndSettle();
      expect(find.text('Already loaded'), findsOneWidget);
      expect(find.text('New incoming message'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox());
      changes.dispose();
    },
  );
  testWidgets('9771 chat sends using the explicitly selected SIM', (
    tester,
  ) async {
    expect(isSmsRecipient('9771'), isTrue);
    expect(isSmsRecipient('+9771'), isFalse);
    final preview = SmsMessage(
      id: '',
      sender: '9771',
      receivedAt: DateTime.now(),
      unread: false,
    );
    int? usedSim;
    var sends = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: SmsConversation(
          preview: preview,
          newConversation: true,
          initialMessages: const [],
          sendingSims: const [
            SmsSendingSim(id: 2, label: 'Jazz'),
            SmsSendingSim(id: 4, label: 'Zong'),
          ],
          initialSendingSim: 2,
          fetchPage: (_) async => [],
          markSeen: (_) async {},
          sendMessage: (text, id, sub) async {
            sends++;
            usedSim = sub;
            return SmsMessage(
              id: id,
              sender: '9771',
              body: text,
              receivedAt: DateTime.now(),
              unread: false,
              outgoing: true,
              sendStatus: 'queued',
              subscriptionId: sub,
              simLabel: 'Zong',
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Jazz'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Zong').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'TOK');
    await tester.pump();
    await tester.tap(find.byTooltip('Send SMS'));
    await tester.pumpAndSettle();
    expect(usedSim, 4);
    expect(sends, 1);
    expect(find.text('TOK'), findsOneWidget);
    expect(find.textContaining(' | Zong'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
    'Live reply appears while status polling and mark-read are still blocked',
    (tester) async {
      final changes = ValueNotifier<int>(0);
      final updates = ValueNotifier<List<SmsMessage>>([]);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final status = Completer<List<SmsMessage>>();
      final read = Completer<void>();
      final old = SmsMessage(
        id: 'old',
        sender: '9771',
        body: 'Earlier reply',
        receivedAt: DateTime.now(),
        unread: false,
      );
      final queued = SmsMessage(
        id: 'queued',
        sender: '9771',
        body: 'TOK',
        receivedAt: DateTime.now(),
        unread: false,
        outgoing: true,
        sendStatus: 'queued',
      );
      final fresh = SmsMessage(
        id: 'new-reply',
        sender: '9771',
        body: 'Immediate fuel relief reply',
        receivedAt: DateTime.now(),
        unread: true,
      );
      var fetches = 0;
      var polls = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: old,
            initialMessages: [queued, old],
            changes: changes,
            updates: updates,
            fetchPage: (_) async {
              fetches++;
              return [fresh, queued, old];
            },
            markSeen: (_) => read.future,
            pollOutgoing: (_) {
              polls++;
              return status.future;
            },
            sendMessage: (_, _, _) async => queued,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 8));
      expect(polls, 1);
      changes.value++;
      updates.value = [fresh];
      await tester.pump();
      expect(find.text('Immediate fuel relief reply'), findsOneWidget);
      expect(find.text('Earlier reply'), findsOneWidget);
      expect(fetches, 0);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      // A push for another sender must not leak into the open conversation.
      updates.value = [
        SmsMessage(
          id: 'other',
          sender: 'OTHER',
          body: 'Another chat',
          receivedAt: DateTime.now(),
          unread: true,
        ),
      ];
      await tester.pump();
      expect(find.text('Another chat'), findsNothing);
      status.complete([queued]);
      await tester.pumpAndSettle();
      expect(
        fetches,
        1,
        reason: 'Refresh requested during polling must run afterwards',
      );
      expect(find.text('Immediate fuel relief reply'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      read.complete();
      await tester.pumpWidget(const SizedBox());
      changes.dispose();
      updates.dispose();
    },
  );

  testWidgets(
    'Push during first load survives a stale response without a loading overlay',
    (tester) async {
      final changes = ValueNotifier<int>(0);
      final updates = ValueNotifier<List<SmsMessage>>([]);
      final initial = Completer<List<SmsMessage>>();
      final old = SmsMessage(
        id: 'old',
        sender: '9771',
        body: 'Earlier reply',
        receivedAt: DateTime.now(),
        unread: false,
      );
      final fresh = SmsMessage(
        id: 'new',
        sender: '9771',
        body: 'Reply received during load',
        receivedAt: DateTime.now(),
        unread: false,
      );
      var fetches = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: old,
            changes: changes,
            updates: updates,
            fetchPage: (_) {
              fetches++;
              return fetches == 1 ? initial.future : Future.value([fresh, old]);
            },
            markSeen: (_) async {},
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      updates.value = [fresh];
      changes.value++;
      await tester.pump();
      expect(find.text('Reply received during load'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      initial.complete([old]);
      await tester.pumpAndSettle();
      expect(fetches, 2);
      expect(find.text('Reply received during load'), findsOneWidget);
      expect(find.text('Earlier reply'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      changes.dispose();
      updates.dispose();
    },
  );
  test(
    'Fresh-device login and password reset preserve the actual password',
    () async {
      var resetRequests = 0;
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['email'], 'test@example.com');
        if (request.url.path.endsWith('sendOobCode')) {
          resetRequests++;
          expect(body['requestType'], 'PASSWORD_RESET');
          return http.Response('{}', 200);
        }
        if (body['password'] != ' actual-password ') {
          return http.Response(
            jsonEncode({
              'error': {'message': 'INVALID_LOGIN_CREDENTIALS'},
            }),
            400,
          );
        }
        return http.Response(
          jsonEncode({
            'idToken': 'session',
            'refreshToken': 'refresh',
            'email': 'test@example.com',
          }),
          200,
        );
      });
      await http.runWithClient(() async {
        final session = FirebaseSession(apiKey: 'project-key');
        await session.initialize();
        expect(session.signedIn, false);
        await expectLater(
          session.authenticate('TEST@example.com', 'wrong'),
          throwsFormatException,
        );
        expect(session.signedIn, false);
        expect(resetRequests, 0);
        await session.resetPassword(' TEST@example.com ');
        expect(resetRequests, 1);
        await session.authenticate(' TEST@example.com ', ' actual-password ');
        expect(session.signedIn, true);
        session.dispose();
      }, () => client);
    },
  );

  testWidgets('Forgot password uses the email without requiring a password', (
    tester,
  ) async {
    String? resetEmail;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BridgeAuthForm(
            busy: false,
            onSubmit: (_, _, _, _, _) async {},
            onResetPassword: (email) async {
              resetEmail = email;
            },
          ),
        ),
      ),
    );
    await tester.enterText(
      find.byType(TextFormField).first,
      'test@example.com',
    );
    await tester.ensureVisible(find.text('Forgot password?'));
    await tester.tap(find.text('Forgot password?'));
    await tester.pumpAndSettle();
    expect(resetEmail, 'test@example.com');
    expect(find.text('Enter your password.'), findsNothing);
    expect(
      find.textContaining('Check your email for a password reset link.'),
      findsOneWidget,
    );
  });

  testWidgets(
    'Every numeric chat gets working SIM choices even when they arrive later',
    (tester) async {
      final choices = ValueNotifier<List<SmsSendingSim>>([]);
      final sender = '\u200f+92 (300) 123-4567';
      expect(isSmsRecipient(sender), true);
      expect(normalizeSmsRecipient(sender), '+923001234567');
      expect(normalizeSmsRecipient('\u06f9\u06f7\u06f7\u06f1'), '9771');
      final preview = SmsMessage(
        id: 'incoming',
        sender: sender,
        receivedAt: DateTime.now(),
        unread: false,
      );
      int? usedSim;
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: preview,
            initialMessages: [preview],
            sendingChoices: choices,
            initialSendingSim: 4,
            fetchPage: (_) async => [],
            markSeen: (_) async {},
            sendMessage: (text, id, sim) async {
              usedSim = sim;
              return SmsMessage(
                id: id,
                sender: sender,
                body: text,
                receivedAt: DateTime.now(),
                unread: false,
                outgoing: true,
                sendStatus: 'queued',
              );
            },
          ),
        ),
      );
      await tester.enterText(
        find.byType(TextField),
        'Reply to an ordinary number',
      );
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(
              find.byWidgetPredicate(
                (widget) =>
                    widget is IconButton && widget.tooltip == 'Send SMS',
              ),
            )
            .onPressed,
        isNull,
      );
      choices.value = const [
        SmsSendingSim(id: 2, label: 'Jazz'),
        SmsSendingSim(id: 4, label: 'Zong'),
      ];
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Send SMS'));
      await tester.pumpAndSettle();
      expect(usedSim, 4);
      expect(find.text('Reply to an ordinary number'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      choices.dispose();
    },
  );

  testWidgets(
    'Named sender offers a new message instead of a missing composer',
    (tester) async {
      var opened = false;
      final preview = SmsMessage(
        id: 'named',
        sender: 'JAZZ',
        receivedAt: DateTime.now(),
        unread: false,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SmsConversation(
            preview: preview,
            initialMessages: [preview],
            fetchPage: (_) async => [],
            markSeen: (_) async {},
            onNewMessage: () => opened = true,
          ),
        ),
      );
      await tester.tap(find.text('Message a number'));
      expect(opened, true);
    },
  );
  testWidgets('Fast live Sent result survives a delayed queued HTTP response', (
    tester,
  ) async {
    final updates = ValueNotifier<List<SmsMessage>>([]);
    final response = Completer<SmsMessage>();
    final incoming = SmsMessage(
      id: 'incoming',
      sender: '03001234567',
      receivedAt: DateTime.now(),
      unread: false,
    );
    String? id;
    await tester.pumpWidget(
      MaterialApp(
        home: SmsConversation(
          preview: incoming,
          initialMessages: [incoming],
          updates: updates,
          fetchPage: (_) async => [],
          markSeen: (_) async {},
          sendMessage: (text, requestId, sim) {
            id = requestId;
            return response.future;
          },
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'Fast carrier send');
    await tester.pump();
    await tester.tap(find.byTooltip('Send SMS'));
    await tester.pump();
    final sent = SmsMessage(
      id: id!,
      sender: incoming.sender,
      body: 'Fast carrier send',
      receivedAt: DateTime.now(),
      unread: false,
      outgoing: true,
      sendStatus: 'sent',
    );
    updates.value = [sent];
    await tester.pump();
    response.complete(
      SmsMessage(
        id: id!,
        sender: incoming.sender,
        body: sent.body,
        receivedAt: sent.receivedAt,
        unread: false,
        outgoing: true,
        sendStatus: 'queued',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Sent'), findsOneWidget);
    expect(find.textContaining('\u00b7 Queued'), findsNothing);
    expect(find.text('Fast carrier send'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    updates.dispose();
  });
}
