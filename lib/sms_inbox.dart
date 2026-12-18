import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';

String normalizeSmsRecipient(String number) {
  final cleaned = number
      .replaceFirst(RegExp(r'^tel:', caseSensitive: false), '')
      .replaceAll(
        RegExp(r'[\s().\-\u200B-\u200F\u202A-\u202E\u2066-\u2069\uFEFF]'),
        '',
      )
      .replaceAll('\uFF0B', '+');
  return String.fromCharCodes(
    cleaned.runes.map(
      (rune) => rune >= 0x660 && rune <= 0x669
          ? rune - 0x660 + 48
          : rune >= 0x6f0 && rune <= 0x6f9
          ? rune - 0x6f0 + 48
          : rune,
    ),
  );
}

bool isSmsRecipient(String number) => RegExp(
  r'^(?:[0-9]{3,6}|\+?[0-9]{7,15})$',
).hasMatch(normalizeSmsRecipient(number));
String? smsSenderKey(String? sender) => sender == null
    ? null
    : isSmsRecipient(sender)
    ? normalizeSmsRecipient(sender)
    : sender;

class SmsSendingSim {
  const SmsSendingSim({required this.id, required this.label});
  final int id;
  final String label;
}

class SmsMessage {
  const SmsMessage({
    required this.id,
    required this.receivedAt,
    required this.unread,
    this.sender,
    this.contactName,
    this.body,
    this.outgoing = false,
    this.sendStatus,
    this.sendError,
    this.subscriptionId,
    this.simLabel,
  });

  factory SmsMessage.fromRow(Map<String, dynamic> row) => SmsMessage(
    id: row['id'] as String,
    sender: row['sender'] as String?,
    contactName: row['contact_name'] as String?,
    body: row['message'] as String?,
    receivedAt: DateTime.parse(row['received_at'] as String).toLocal(),
    unread: row['read_at'] == null && row['direction'] != 'outgoing',
    outgoing: row['direction'] == 'outgoing',
    subscriptionId:
        (row['sender_subscription_id'] ?? row['subscription_id']) as int?,
    simLabel: (row['sender_sim_label'] ?? row['sim_label']) as String?,
    sendStatus:
        row['outgoing_status'] == 'queued' &&
            (row['expires_at'] as num? ?? double.infinity) <
                DateTime.now().millisecondsSinceEpoch
        ? 'expired'
        : row['outgoing_status'] as String?,
    sendError: row['send_error'] as String?,
  );

  final String id;
  final String? sender;
  final String? contactName;
  final String? body;
  final DateTime receivedAt;
  final bool unread;
  final bool outgoing;
  final String? sendStatus;
  final String? sendError;
  final int? subscriptionId;
  final String? simLabel;

  SmsMessage asRead() => SmsMessage(
    id: id,
    sender: sender,
    contactName: contactName,
    body: body,
    receivedAt: receivedAt,
    unread: false,
    outgoing: outgoing,
    sendStatus: sendStatus,
    sendError: sendError,
    subscriptionId: subscriptionId,
    simLabel: simLabel,
  );

  Map<String, dynamic> toRow() => {
    'id': id,
    'sender': sender,
    'contact_name': contactName,
    'message': body,
    'received_at': receivedAt.toUtc().toIso8601String(),
    'read_at': unread ? null : true,
    'direction': outgoing ? 'outgoing' : 'incoming',
    'outgoing_status': sendStatus,
    'send_error': sendError,
    'sender_subscription_id': subscriptionId,
    'sender_sim_label': simLabel,
    if (outgoing) 'expires_at': receivedAt.millisecondsSinceEpoch + 3600000,
  };

  String get statusLabel => switch (sendStatus) {
    'queued' => 'Queued',
    'sending' => 'Sending',
    'sent' => 'Sent',
    'failed' => 'Failed',
    'expired' => 'Expired',
    'unknown' => 'Result unconfirmed',
    _ => '',
  };

  String get title => contactName ?? sender ?? 'Protected SMS';
  String get preview => body ?? 'Message text kept private';
}

SmsMessage preferSmsUpdate(SmsMessage? current, SmsMessage incoming) {
  if (current != null && current.outgoing && incoming.outgoing) {
    const order = {
      'queued': 0,
      'sending': 1,
      'unknown': 2,
      'failed': 2,
      'expired': 2,
      'sent': 3,
    };
    if ((order[current.sendStatus] ?? -1) >
        (order[incoming.sendStatus] ?? -1)) {
      return current;
    }
  }
  return current != null && !current.unread && incoming.unread
      ? incoming.asRead()
      : incoming;
}

String _formatDay(BuildContext context, DateTime value) {
  final localizations = MaterialLocalizations.of(context);
  final now = DateTime.now();
  if (DateUtils.isSameDay(now, value)) return 'Today';
  if (DateUtils.isSameDay(DateTime(now.year, now.month, now.day - 1), value)) {
    return 'Yesterday';
  }
  return localizations.formatShortDate(value);
}

String _formatTime(BuildContext context, DateTime value) {
  return MaterialLocalizations.of(context).formatTimeOfDay(
    TimeOfDay.fromDateTime(value),
    alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
  );
}

class InboxHeader extends StatelessWidget {
  const InboxHeader({
    super.key,
    required this.unread,
    this.title = 'Messages',
    this.icon = Icons.forum_outlined,
  });
  final int unread;
  final String title;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: theme.textTheme.headlineLarge?.copyWith(
                fontWeight: FontWeight.w800,
                letterSpacing: -1.2,
              ),
            ),
          ),
          if (unread > 0)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              decoration: BoxDecoration(
                color: theme.colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text('$unread new', style: theme.textTheme.labelMedium),
            ),
        ],
      ),
    );
  }
}

class SmsInbox extends StatefulWidget {
  const SmsInbox({
    super.key,
    required this.messages,
    required this.loading,
    required this.hasMore,
    required this.onOpen,
    required this.onRefresh,
    required this.onMore,
    this.unreadBySender = const {},
  });
  final List<SmsMessage> messages;
  final bool loading;
  final bool hasMore;
  final ValueChanged<SmsMessage> onOpen;
  final Future<void> Function() onRefresh;
  final VoidCallback? onMore;
  final Map<String?, int> unreadBySender;

  @override
  State<SmsInbox> createState() => _SmsInboxState();
}

class _SmsInboxState extends State<SmsInbox> {
  String _search = '';
  bool _unreadOnly = false;

  @override
  Widget build(BuildContext context) {
    final conversations = <String?, List<SmsMessage>>{};
    for (final message in widget.messages) {
      conversations
          .putIfAbsent(smsSenderKey(message.sender), () => [])
          .add(message);
    }
    final threads = conversations.values.where((thread) {
      final unread =
          (widget.unreadBySender[smsSenderKey(thread.first.sender)] ??
              thread.where((message) => message.unread).length) >
          0;
      return (!_unreadOnly || unread) &&
          thread.any(
            (message) =>
                ('${message.title} ${message.sender ?? ''} ${message.preview}')
                    .toLowerCase()
                    .contains(_search),
          );
    }).toList();
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 15),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  onChanged: (value) =>
                      setState(() => _search = value.trim().toLowerCase()),
                  decoration: const InputDecoration(
                    hintText: 'Search messages',
                    prefixIcon: Icon(Icons.search_rounded, size: 21),
                    contentPadding: EdgeInsets.symmetric(vertical: 11),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              IconButton.filledTonal(
                tooltip: _unreadOnly
                    ? 'Show all messages'
                    : 'Show unread messages',
                onPressed: () => setState(() => _unreadOnly = !_unreadOnly),
                icon: Icon(
                  _unreadOnly
                      ? Icons.mark_chat_unread_rounded
                      : Icons.filter_list_rounded,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: widget.onRefresh,
            child: ListView.separated(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
              itemCount: threads.isEmpty
                  ? 1
                  : threads.length + (widget.hasMore ? 1 : 0),
              separatorBuilder: (context, index) => Divider(
                indent: 70,
                height: 1,
                thickness: 0.6,
                color: colors.outlineVariant,
              ),
              itemBuilder: (context, index) {
                if (threads.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 54),
                    child: BridgeEmptyState(
                      icon: Icons.forum_outlined,
                      title: widget.loading
                          ? 'Loading messages'
                          : _search.isNotEmpty || _unreadOnly
                          ? 'No matching messages'
                          : 'No messages yet',
                      description: widget.hasMore
                          ? 'Load older messages to search further.'
                          : null,
                    ),
                  );
                }
                if (index == threads.length) {
                  return TextButton(
                    onPressed: widget.onMore,
                    child: const Text('Load older messages'),
                  );
                }
                final thread = threads[index];
                final latest = thread.first;
                final unread =
                    widget.unreadBySender[smsSenderKey(latest.sender)] ??
                    thread.where((message) => message.unread).length;
                final when = _formatDay(context, latest.receivedAt) == 'Today'
                    ? _formatTime(context, latest.receivedAt)
                    : _formatDay(context, latest.receivedAt);
                return InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => widget.onOpen(latest),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 18,
                      horizontal: 2,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _SenderAvatar(message: latest),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      latest.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: text.titleMedium?.copyWith(
                                        fontWeight: unread > 0
                                            ? FontWeight.w800
                                            : FontWeight.w600,
                                        letterSpacing: -0.3,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    when,
                                    style: text.labelSmall?.copyWith(
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 5),
                              Text(
                                latest.preview,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: text.bodyMedium?.copyWith(
                                  color: colors.onSurfaceVariant,
                                  height: 1.5,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(left: 8, top: 3),
                          child: unread > 0
                              ? Semantics(
                                  label: '$unread unread messages',
                                  child: ExcludeSemantics(
                                    child: Container(
                                      constraints: const BoxConstraints(
                                        minWidth: 25,
                                        minHeight: 25,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 4,
                                      ),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFFF453A),
                                        borderRadius: BorderRadius.circular(20),
                                      ),
                                      child: Text(
                                        unread > 99 ? '99+' : '$unread',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 12,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ),
                                  ),
                                )
                              : Icon(
                                  Icons.chevron_right_rounded,
                                  size: 19,
                                  color: colors.outline,
                                ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        if (threads.isEmpty && widget.hasMore)
          TextButton(
            onPressed: widget.onMore,
            child: const Text('Load older messages'),
          ),
      ],
    );
  }
}

class _SenderAvatar extends StatelessWidget {
  const _SenderAvatar({required this.message});

  final SmsMessage message;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final label = (message.contactName ?? message.sender)?.trim();
    final initial =
        label != null && RegExp(r'^\p{L}', unicode: true).hasMatch(label)
        ? label.characters.first.toUpperCase()
        : null;
    final protected = message.sender == null;
    return Container(
      width: 52,
      height: 52,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        color: protected
            ? colors.surfaceContainerHighest
            : colors.primaryContainer,
      ),
      child: initial == null
          ? Icon(
              protected ? Icons.lock_outline : Icons.person_outline,
              color: protected
                  ? colors.onSurfaceVariant
                  : colors.onPrimaryContainer,
              size: 22,
            )
          : Text(
              initial,
              style: TextStyle(
                color: colors.onPrimaryContainer,
                fontWeight: FontWeight.w800,
                fontSize: 19,
              ),
            ),
    );
  }
}

class SmsConversation extends StatefulWidget {
  const SmsConversation({
    super.key,
    required this.preview,
    required this.fetchPage,
    required this.markSeen,
    this.sendMessage,
    this.newConversation = false,
    this.pollOutgoing,
    this.initialMessages,
    this.hasMoreHistory,
    this.changes,
    this.updates,
    this.sendingSims,
    this.sendingChoices,
    this.initialSendingSim,
    this.onSendingSimChanged,
    this.onNewMessage,
  });

  final VoidCallback? onNewMessage;
  final List<SmsSendingSim>? sendingSims;
  final ValueNotifier<List<SmsSendingSim>>? sendingChoices;
  final int? initialSendingSim;
  final ValueChanged<int>? onSendingSimChanged;
  final bool? hasMoreHistory;
  final List<SmsMessage>? initialMessages;
  final ValueNotifier<int>? changes;
  final ValueNotifier<List<SmsMessage>>? updates;
  final SmsMessage preview;
  final Future<List<SmsMessage>> Function(int offset) fetchPage;
  final Future<void> Function(List<String> ids) markSeen;
  final Future<SmsMessage> Function(
    String text,
    String requestId,
    int? subscriptionId,
  )?
  sendMessage;
  final bool newConversation;
  final Future<List<SmsMessage>> Function(List<String> ids)? pollOutgoing;

  static const pageSize = 50;

  @override
  State<SmsConversation> createState() => _SmsConversationState();
}

class _SmsConversationState extends State<SmsConversation>
    with WidgetsBindingObserver {
  final _messages = <SmsMessage>[];
  bool _loading = true;
  bool _hasMore = false;
  bool _failed = false;
  bool _refreshing = false;
  bool _refreshAgain = false;
  final Set<String> _reading = {};
  bool _sending = false;
  final _draft = TextEditingController();
  Timer? _timer;
  String? _requestId;
  String? _pendingText;
  String? _sendError;
  int? _sendingSubscription;
  int? _pendingSubscription;
  List<SmsSendingSim>? get _availableSims =>
      widget.sendingChoices?.value ?? widget.sendingSims;
  bool get _senderReady =>
      _availableSims == null || _sendingSubscription != null;

  void _updateSendingChoices() {
    final sims = _availableSims ?? [];
    if (!sims.any((sim) => sim.id == _sendingSubscription)) {
      setState(
        () => _sendingSubscription =
            sims.any((sim) => sim.id == widget.initialSendingSim)
            ? widget.initialSendingSim
            : sims.firstOrNull?.id,
      );
    } else {
      setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.changes?.addListener(_refreshRecent);
    widget.updates?.addListener(_applyUpdates);
    widget.sendingChoices?.addListener(_updateSendingChoices);
    final sims = _availableSims ?? [];
    _sendingSubscription = sims.any((sim) => sim.id == widget.initialSendingSim)
        ? widget.initialSendingSim
        : sims.firstOrNull?.id;
    final initial = widget.initialMessages;
    if (initial != null) {
      _messages.addAll(initial);
      _loading = false;
      _hasMore =
          widget.hasMoreHistory ?? initial.length >= SmsConversation.pageSize;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _markVisibleRead(initial);
      });
    } else {
      _load();
    }
    if (widget.sendMessage != null) {
      _timer = Timer.periodic(const Duration(seconds: 8), (_) {
        if (mounted &&
            ModalRoute.of(context)?.isCurrent == true &&
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed) {
          _pollStatus();
        }
      });
    }
  }

  void _applyUpdates() {
    if (!mounted) return;
    final rows = widget.updates!.value
        .where(
          (row) =>
              smsSenderKey(row.sender) == smsSenderKey(widget.preview.sender),
        )
        .toList();
    if (rows.isEmpty) return;
    setState(() => _merge(rows));
    _markVisibleRead(rows);
  }

  void _markVisibleRead(List<SmsMessage> rows) {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final ids = rows
        .where((row) => row.unread && !_reading.contains(row.id))
        .map((row) => row.id)
        .toList();
    if (ids.isEmpty) return;
    _reading.addAll(ids);
    unawaited(
      widget
          .markSeen(ids)
          .catchError((_) {})
          .whenComplete(() => _reading.removeAll(ids)),
    );
  }

  Future<void> _pollStatus() async {
    if (_refreshing || _loading) return;
    final pending = _messages
        .where(
          (message) =>
              message.outgoing &&
              ['queued', 'sending', 'unknown'].contains(message.sendStatus),
        )
        .take(20)
        .map((message) => message.id)
        .toList();
    if (pending.isEmpty) return;
    _refreshing = true;
    try {
      final rows =
          await (widget.pollOutgoing?.call(pending) ?? widget.fetchPage(0));
      if (mounted) setState(() => _merge(rows));
    } catch (_) {
      /* Keep the last confirmed status until the connection returns. */
    } finally {
      _refreshing = false;
      if (_refreshAgain && mounted) unawaited(_refreshRecent());
    }
  }

  void _merge(List<SmsMessage> page) {
    final rows = {for (final message in _messages) message.id: message};
    for (final message in page) {
      rows[message.id] = preferSmsUpdate(rows[message.id], message);
    }
    _messages
      ..clear()
      ..addAll(rows.values);
    _messages.sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
  }

  Future<void> _refreshRecent() async {
    _refreshAgain = true;
    if (_refreshing || _loading) return;
    do {
      _refreshAgain = false;
      _refreshing = true;
      try {
        final page = await widget.fetchPage(0);
        if (!mounted) return;
        setState(() => _merge(page));
        _markVisibleRead(page);
      } catch (_) {
        // Keep the loaded conversation available while offline.
      } finally {
        _refreshing = false;
      }
    } while (_refreshAgain && mounted);
  }

  Future<void> _send() async {
    if (_sending ||
        !_senderReady ||
        widget.sendMessage == null ||
        (_pendingText ?? _draft.text).trim().isEmpty) {
      return;
    }
    _pendingText ??= _draft.text.trim();
    if (_pendingText!.length > 1600) {
      setState(() => _sendError = 'Keep the message within 1600 characters.');
      _pendingText = null;
      return;
    }
    if (_requestId == null) {
      _pendingSubscription = _sendingSubscription;
      final random = Random.secure();
      final bytes = List.generate(16, (_) => random.nextInt(256));
      bytes[6] = (bytes[6] & 15) | 64;
      bytes[8] = (bytes[8] & 63) | 128;
      final hex = bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      _requestId =
          '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _sending = true;
      _sendError = null;
    });
    try {
      final message = await widget.sendMessage!(
        _pendingText!,
        _requestId!,
        _pendingSubscription,
      );
      if (!mounted) return;
      setState(() {
        _merge([message]);
        _draft.clear();
        _requestId = null;
        _pendingText = null;
        _pendingSubscription = null;
      });
      await _refreshRecent();
    } catch (error) {
      if (mounted) {
        setState(
          () => _sendError =
              '${error is FormatException ? error.message : 'Could not confirm the request.'} Tap retry to check the same request.',
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshRecent();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _draft.dispose();
    widget.changes?.removeListener(_refreshRecent);
    widget.updates?.removeListener(_applyUpdates);
    widget.sendingChoices?.removeListener(_updateSendingChoices);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.fetchPage(_messages.length);
      if (!mounted) return;
      setState(() {
        _merge(page);
        _hasMore = page.length == SmsConversation.pageSize;
      });
      _markVisibleRead(page);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) {
        setState(() => _loading = false);
        if (_refreshAgain) unawaited(_refreshRecent());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final sender = widget.preview;
    final messages = _messages.isEmpty && !widget.newConversation
        ? [sender]
        : _messages;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 66,
        titleSpacing: 0,
        title: Row(
          children: [
            _SenderAvatar(message: sender),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    sender.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.titleMedium,
                  ),
                  if (sender.contactName != null && sender.sender != null)
                    Text(
                      sender.sender!,
                      style: text.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_loading && _messages.isEmpty)
              const LinearProgressIndicator(minHeight: 2),
            if (_failed)
              TextButton.icon(
                onPressed: _loading ? null : _load,
                icon: const Icon(Icons.refresh),
                label: const Text('Retry message sync'),
              ),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 660),
                  child: ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
                    itemCount: messages.length + (_hasMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index == messages.length) {
                        return TextButton(
                          onPressed: _loading ? null : _load,
                          child: const Text('Load older messages'),
                        );
                      }
                      final message = messages[index];
                      final showDay =
                          index == messages.length - 1 ||
                          !DateUtils.isSameDay(
                            messages[index + 1].receivedAt,
                            message.receivedAt,
                          );
                      return Column(
                        crossAxisAlignment: message.outgoing
                            ? CrossAxisAlignment.end
                            : CrossAxisAlignment.start,
                        children: [
                          if (showDay)
                            Center(
                              child: Padding(
                                padding: const EdgeInsets.only(
                                  top: 12,
                                  bottom: 14,
                                ),
                                child: Text(
                                  _formatDay(context, message.receivedAt),
                                  style: text.labelMedium?.copyWith(
                                    color: colors.onSurfaceVariant,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ),
                          Align(
                            alignment: message.outgoing
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: Container(
                              constraints: const BoxConstraints(maxWidth: 500),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 15,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: message.outgoing
                                    ? colors.primaryContainer
                                    : colors.surface,
                                border: Border.all(
                                  color: colors.outlineVariant,
                                ),
                                borderRadius: message.outgoing
                                    ? const BorderRadius.only(
                                        topLeft: Radius.circular(21),
                                        topRight: Radius.circular(17),
                                        bottomLeft: Radius.circular(21),
                                        bottomRight: Radius.circular(5),
                                      )
                                    : const BorderRadius.only(
                                        topLeft: Radius.circular(17),
                                        topRight: Radius.circular(21),
                                        bottomRight: Radius.circular(21),
                                        bottomLeft: Radius.circular(5),
                                      ),
                              ),
                              child: SelectableText(
                                message.body ??
                                    'This message contains or may contain private information.',
                                style: text.bodyLarge?.copyWith(
                                  color: colors.onSurface,
                                  height: 1.45,
                                ),
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(
                              left: 5,
                              top: 4,
                              bottom: 12,
                            ),
                            child: Text(
                              '${_formatTime(context, message.receivedAt)}${message.outgoing ? ' · ${message.statusLabel}' : ''}${message.simLabel == null ? '' : ' | ${message.simLabel}'}',
                              style: text.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ),
                          if (message.outgoing && message.sendError != null)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Text(
                                message.sendError!,
                                style: text.bodySmall?.copyWith(
                                  color: colors.error,
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
            if (widget.sendMessage == null && widget.onNewMessage != null)
              Padding(
                padding: const EdgeInsets.all(14),
                child: Column(
                  children: [
                    const Text(
                      'This sender name cannot receive SMS replies. Choose a phone number to send a message.',
                    ),
                    const SizedBox(height: 8),
                    FilledButton.icon(
                      onPressed: widget.onNewMessage,
                      icon: const Icon(Icons.edit_square),
                      label: const Text('Message a number'),
                    ),
                  ],
                ),
              ),
            if (widget.sendMessage != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                child: Column(
                  children: [
                    if (_availableSims != null && _availableSims!.isNotEmpty)
                      Row(
                        children: [
                          const Icon(Icons.sim_card_outlined, size: 18),
                          const SizedBox(width: 8),
                          const Text('Send using'),
                          const SizedBox(width: 8),
                          Expanded(
                            child: DropdownButton<int>(
                              value: _sendingSubscription,
                              isExpanded: true,
                              underline: const SizedBox(),
                              items: _availableSims!
                                  .map(
                                    (sim) => DropdownMenuItem<int>(
                                      value: sim.id,
                                      child: Text(
                                        sim.label,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  )
                                  .toList(),
                              onChanged: _sending || _requestId != null
                                  ? null
                                  : (id) {
                                      if (id == null) return;
                                      setState(() => _sendingSubscription = id);
                                      widget.onSendingSimChanged?.call(id);
                                    },
                            ),
                          ),
                        ],
                      ),
                    if (!_senderReady)
                      Text(
                        'SMS sending is not ready. Open Settings on Android and enable Send SMS from iPhone.',
                        style: text.bodySmall?.copyWith(color: colors.error),
                      ),
                    if (_sendError != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          _sendError!,
                          style: TextStyle(color: colors.error),
                        ),
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _draft,
                            readOnly: _sending || _requestId != null,
                            minLines: 1,
                            maxLines: 5,
                            maxLength: 1600,
                            textCapitalization: TextCapitalization.sentences,
                            decoration: const InputDecoration(
                              hintText: 'Text message',
                              counterText: '',
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          tooltip: _requestId == null
                              ? 'Send SMS'
                              : 'Retry same request',
                          onPressed:
                              _sending ||
                                  !_senderReady ||
                                  (_pendingText ?? _draft.text).trim().isEmpty
                              ? null
                              : _send,
                          icon: _sending
                              ? const SizedBox(
                                  width: 19,
                                  height: 19,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Icon(
                                  _requestId == null
                                      ? Icons.arrow_upward_rounded
                                      : Icons.refresh,
                                ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      'Sends a carrier SMS using the chosen SIM balance. Queued requests expire after 1 hour.',
                      style: text.labelSmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class BridgeEmptyState extends StatelessWidget {
  const BridgeEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.description,
  });

  final IconData icon;
  final String title;
  final String? description;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 29,
              backgroundColor: colors.primaryContainer,
              foregroundColor: colors.onPrimaryContainer,
              child: Icon(icon, size: 26),
            ),
            const SizedBox(height: 14),
            Text(title, textAlign: TextAlign.center, style: text.titleLarge),
            if (description != null) ...[
              const SizedBox(height: 6),
              Text(
                description!,
                textAlign: TextAlign.center,
                style: text.bodyMedium,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
