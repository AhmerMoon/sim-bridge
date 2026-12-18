import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'sms_inbox.dart';

class BridgeCall {
  BridgeCall.fromRow(Map<String, dynamic> row)
    : id = row['id'] as String,
      number = row['number'] as String?,
      contact = row['contact_name'] as String?,
      started = DateTime.parse(row['started_at'] as String).toLocal(),
      status = row['status'] as String,
      durationSeconds = row['duration_seconds'] as int?,
      unread = row['read_at'] == null;

  BridgeCall asRead() => BridgeCall.fromRow({
    'id': id,
    'number': number,
    'contact_name': contact,
    'started_at': started.toIso8601String(),
    'status': status,
    'duration_seconds': durationSeconds,
    'read_at': true,
  });

  Map<String, dynamic> toRow() => {
    'id': id,
    'number': number,
    'contact_name': contact,
    'started_at': started.toUtc().toIso8601String(),
    'status': status,
    'duration_seconds': durationSeconds,
    'read_at': unread ? null : true,
  };

  final String id;
  final String? number;
  final String? contact;
  final DateTime started;
  final String status;
  final int? durationSeconds;
  final bool unread;

  String get caller => contact ?? number ?? 'Unknown number';

  String get outcome => switch (status) {
    'ringing' => 'Incoming call',
    'missed' => 'Missed call',
    'answered' => 'Answered',
    'declined' => 'Declined',
    _ => 'Call ended',
  };

  IconData get icon => switch (status) {
    'missed' => Icons.phone_missed_rounded,
    'declined' => Icons.call_end_rounded,
    _ => Icons.call_received_rounded,
  };

  String? get duration {
    final seconds = durationSeconds;
    if (seconds == null) return null;
    if (seconds < 60) return '${seconds}s';
    return '${seconds ~/ 60}m ${seconds % 60}s';
  }
}

class CallHistory extends StatefulWidget {
  const CallHistory({
    super.key,
    required this.calls,
    required this.onOpen,
    required this.onRefresh,
    required this.onMore,
  });
  final List<BridgeCall> calls;
  final ValueChanged<BridgeCall> onOpen;
  final Future<void> Function() onRefresh;
  final VoidCallback? onMore;

  @override
  State<CallHistory> createState() => _CallHistoryState();
}

class _CallHistoryState extends State<CallHistory> {
  bool _missedOnly = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final locale = MaterialLocalizations.of(context);
    final calls = widget.calls
        .where((call) => !_missedOnly || call.status == 'missed')
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 0, 22, 16),
          child: Row(
            children: [
              ChoiceChip(
                label: const Text('All calls'),
                selected: !_missedOnly,
                onSelected: (_) => setState(() => _missedOnly = false),
              ),
              const SizedBox(width: 10),
              ChoiceChip(
                label: const Text('Missed'),
                selected: _missedOnly,
                onSelected: (_) => setState(() => _missedOnly = true),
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
              itemCount: calls.isEmpty
                  ? 1
                  : calls.length + (widget.onMore == null ? 0 : 1),
              separatorBuilder: (context, index) => Divider(
                indent: 70,
                height: 1,
                thickness: 0.6,
                color: colors.outlineVariant,
              ),
              itemBuilder: (context, index) {
                if (calls.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 54),
                    child: BridgeEmptyState(
                      icon: Icons.call_outlined,
                      title: _missedOnly ? 'No missed calls' : 'No calls yet',
                    ),
                  );
                }
                if (index == calls.length) {
                  return TextButton(
                    onPressed: widget.onMore,
                    child: const Text('Load older calls'),
                  );
                }
                final call = calls[index];
                final missed = call.status == 'missed';
                final today = DateUtils.isSameDay(DateTime.now(), call.started);
                final time = today
                    ? locale.formatTimeOfDay(
                        TimeOfDay.fromDateTime(call.started),
                      )
                    : locale.formatShortDate(call.started);
                final initials = call.contact
                    ?.trim()
                    .split(RegExp(r'\s+'))
                    .where((word) => word.isNotEmpty)
                    .take(2)
                    .map((word) => word.characters.first.toUpperCase())
                    .join();
                return InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => widget.onOpen(call),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 18,
                      horizontal: 2,
                    ),
                    child: Row(
                      children: [
                        CircleAvatar(
                          radius: 26,
                          backgroundColor: missed
                              ? const Color(0xFF40262F)
                              : colors.primaryContainer,
                          foregroundColor: missed
                              ? const Color(0xFFFFA0AB)
                              : colors.onPrimaryContainer,
                          child: initials != null && initials.isNotEmpty
                              ? Text(
                                  initials,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                  ),
                                )
                              : const Icon(Icons.person_outline, size: 27),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                call.caller,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(
                                  color: missed
                                      ? const Color(0xFFFF879B)
                                      : colors.onSurface,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                ),
                              ),
                              const SizedBox(height: 5),
                              Row(
                                children: [
                                  Icon(
                                    call.icon,
                                    size: 15,
                                    color: colors.onSurfaceVariant,
                                  ),
                                  const SizedBox(width: 5),
                                  Expanded(
                                    child: Text(
                                      [
                                        call.outcome,
                                        if (call.duration != null)
                                          call.duration!,
                                      ].join(' / '),
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(
                                            color: colors.onSurfaceVariant,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                              if (call.contact != null && call.number != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Text(
                                    call.number!,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: colors.outline,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Text(
                              time,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 9),
                            Icon(
                              call.unread ? Icons.circle : Icons.info_outline,
                              size: call.unread ? 7 : 17,
                              color: colors.primary,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
        if (calls.isEmpty && widget.onMore != null)
          TextButton(
            onPressed: widget.onMore,
            child: const Text('Load older calls'),
          ),
      ],
    );
  }
}

Future<void> showCallDetails(BuildContext context, BridgeCall call) {
  final theme = Theme.of(context);
  final locale = MaterialLocalizations.of(context);
  final date = locale.formatFullDate(call.started);
  final time = locale.formatTimeOfDay(TimeOfDay.fromDateTime(call.started));
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (context) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(call.caller, style: theme.textTheme.headlineSmall),
            if (call.contact != null && call.number != null)
              SelectableText(call.number!),
            const SizedBox(height: 12),
            Text(call.outcome, style: theme.textTheme.titleMedium),
            Text('$date · $time'),
            if (call.duration != null) Text('Duration  ${call.duration}'),
            if (call.number != null)
              TextButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: call.number!));
                  if (context.mounted) Navigator.of(context).pop();
                },
                icon: const Icon(Icons.copy_outlined),
                label: const Text('Copy number'),
              ),
          ],
        ),
      ),
    ),
  );
}

BridgeCall preferCallUpdate(BridgeCall? current, BridgeCall incoming) {
  if (current == null) return incoming;
  if (!['ringing', 'ended'].contains(current.status) &&
      ['ringing', 'ended'].contains(incoming.status)) {
    return current;
  }
  if (current.status == incoming.status && !current.unread && incoming.unread) {
    return incoming.asRead();
  }
  return incoming;
}
