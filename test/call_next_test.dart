import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:waiting_room_app_5/local_queue_service.dart';
import 'package:waiting_room_app_5/queue_provider.dart';

class _TestQueueProvider extends QueueProvider {
  _TestQueueProvider({required LocalQueueService localDb})
      : super(
          localDb: localDb,
          enableRemoteSync: false,
        );

  final List<Map<String, String>> remoteCalls = [];

  @override
  Future<void> updateRemoteClientStatus(String clientId, String status, String announcedAt) async {
    remoteCalls.add({'clientId': clientId, 'status': status, 'announcedAt': announcedAt});
  }
}

void main() {
  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  group('QueueProvider.callNextClient', () {
    late LocalQueueService localDb;
    late _TestQueueProvider provider;

    setUp(() async {
      localDb = LocalQueueService(inMemory: true);
      provider = _TestQueueProvider(localDb: localDb);
    });

    tearDown(() async {
      await localDb.close();
    });

    test('selects by priority then arrival time and marks status as called', () async {
      final basePayload = {
        'waiting_room_id': 'room-1',
        'status': 'waiting',
        'is_synced': 1,
      };

      await localDb.insertClientLocally({
        ...basePayload,
        'id': 'low-priority',
        'name': 'Alice',
        'priority': 1,
        'created_at': '2024-01-01T09:00:00Z',
        'arrival_time': '2024-01-01T09:00:00Z',
      });

      await localDb.insertClientLocally({
        ...basePayload,
        'id': 'high-priority',
        'name': 'Bob',
        'priority': 3,
        'created_at': '2024-01-01T10:00:00Z',
        'arrival_time': '2024-01-01T10:00:00Z',
      });

      await localDb.insertClientLocally({
        ...basePayload,
        'id': 'equal-priority-earlier',
        'name': 'Carol',
        'priority': 3,
        'created_at': '2024-01-01T08:30:00Z',
        'arrival_time': '2024-01-01T08:30:00Z',
      });

      await provider.refreshFromLocalOnly(roomId: 'room-1');

      final firstCall = await provider.callNextClient();
      expect(firstCall?['id'], 'equal-priority-earlier');
      expect(firstCall?['status'], 'called');

      final secondCall = await provider.callNextClient();
      expect(secondCall?['id'], 'high-priority');

      final thirdCall = await provider.callNextClient();
      expect(thirdCall?['id'], 'low-priority');

      final fourthCall = await provider.callNextClient();
      expect(fourthCall, isNull);
    });
  });
}

