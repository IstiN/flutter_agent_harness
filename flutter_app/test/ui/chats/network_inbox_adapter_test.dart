import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/network_inbox_adapter.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('exact OpenAPI inbox fixture parses createdAt and opaque base64', () {
    final page = NetworkInboxPage.fromJson({
      'items': [
        {
          'kind': 'channel',
          'networkId': 'net',
          'id': 'general',
          'title': 'General',
          'lastActivity': '2026-08-01T12:00:00Z',
          'unreadCount': 3,
          'lastEnvelope': {
            'id': 'env-1',
            'channelId': 'general',
            'createdAt': '2026-08-01T12:00:00Z',
            'senderId': 'sender',
            'senderName': 'Sender',
            'senderKey': 'key',
            'payload': 'aGVsbG8=',
            'mentions': <String>[],
          },
        },
      ],
      'nextCursor': null,
    });

    expect(page.items.single.unreadCount, 3);
    expect(page.items.single.lastEnvelope?.createdAt, '2026-08-01T12:00:00Z');
    expect(page.items.single.lastEnvelope?.payload, 'aGVsbG8=');
  });

  test('agent inbox row carries unreadCount and dmChannelId', () {
    final page = NetworkInboxPage.fromJson({
      'items': [
        {
          'kind': 'agent',
          'networkId': 'net',
          'id': 'agent-1@dev',
          'title': 'network_poc',
          'unreadCount': 4,
          'dmChannelId': 'dm:user:7:agent-1@dev',
          'deviceId': 'dev',
          'deviceName': 'mymac',
        },
      ],
    });
    expect(page.items.single.unreadCount, 4);
    expect(page.items.single.dmChannelId, 'dm:user:7:agent-1@dev');
    final entry = page.items.single.toEntry();
    expect(entry.unreadCount, 4);
    expect(entry.dmChannelId, 'dm:user:7:agent-1@dev');
    expect(entry.deviceId, 'dev');
    expect(entry.deviceName, 'mymac');
    expect(entry.title, 'network_poc');
  });

  test(
    'agent without a session title falls back to a short id, never a hash',
    () {
      const id = '01a1ceda-c767-7e9e-b16b-203817f2a9c2';
      const item = NetworkInboxItem(
        kind: ChatListEntryKind.networkAgent,
        networkId: '',
        id: id,
        title: '',
        deviceId: 'dev',
        deviceName: 'mymac',
      );
      final entry = item.toEntry();
      expect(entry.title, '01a1ceda…');
      expect(entry.title, isNot(contains(id)));
      expect(entry.deviceName, 'mymac');
      expect(shortNetworkAgentId('vladimir-klyshevich'), 'vladimir-klyshevich');
      expect(
        const NetworkInboxItem(
          kind: ChatListEntryKind.networkChannel,
          networkId: 'net',
          id: 'general',
          title: '',
        ).toEntry().title,
        '',
        reason: 'the agent UUID fallback never invents channel titles',
      );
      // Legacy servers sent the raw id as title; treat it as unknown too.
      expect(
        const NetworkInboxItem(
          kind: ChatListEntryKind.networkAgent,
          networkId: '',
          id: id,
          title: id,
        ).toEntry().title,
        '01a1ceda…',
      );
    },
  );

  test('fixture kind filtering is local and transport-independent', () async {
    final adapter = FixtureNetworkInboxAdapter(
      items: [
        const NetworkInboxItem(
          kind: ChatListEntryKind.networkChannel,
          networkId: 'net',
          id: 'channel',
          title: 'Channel',
          unreadCount: 0,
        ),
        const NetworkInboxItem(
          kind: ChatListEntryKind.networkAgent,
          networkId: 'net',
          id: 'agent',
          title: 'Agent',
        ),
      ],
    );
    final page = await adapter.fetchInbox(
      kinds: {ChatListEntryKind.networkAgent},
    );
    expect(page.items.single.id, 'agent');
    expect(page.items.single.unreadCount, isNull);
  });
}
