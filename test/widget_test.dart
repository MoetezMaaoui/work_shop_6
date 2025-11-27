import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:waiting_room_app_5/connectivity_service.dart';
import 'package:waiting_room_app_5/local_queue_service.dart';
import 'package:waiting_room_app_5/queue_provider.dart';
import 'package:waiting_room_app_5/screens/waiting_room_screen.dart';

Future<QueueProvider> _buildProviderWithClients(List<Map<String, dynamic>> clients) async {
  final localDb = LocalQueueService(inMemory: true);
  final provider = QueueProvider(
    localDb: localDb,
    enableRemoteSync: false,
  );

  for (final client in clients) {
    final record = {
      ...client,
      'waiting_room_id': client['waiting_room_id'] ?? 'room-test',
      'created_at': client['created_at'] ?? DateTime.now().toIso8601String(),
      'arrival_time': client['arrival_time'] ?? client['created_at'] ?? DateTime.now().toIso8601String(),
      'status': client['status'] ?? 'waiting',
      'priority': client['priority'] ?? 0,
      'is_synced': client['is_synced'] ?? 1,
    };
    await localDb.insertClientLocally(record);
  }

  await provider.refreshFromLocalOnly(roomId: 'room-test');
  return provider;
}

Widget _wrapWithProviders(QueueProvider provider, {ConnectivityService? connectivityService}) {
  final connectivity = connectivityService ??
      ConnectivityService(
        initialStatus: true,
        enableMonitoring: false,
      );

  return MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: connectivity),
      ChangeNotifierProvider<QueueProvider>.value(value: provider),
    ],
    child: const MaterialApp(
      home: WaitingRoomScreen(roomId: 'room-test', roomName: 'Waiting Room'),
    ),
  );
}

void main() {
  setUpAll(() {
    databaseFactory = databaseFactoryFfi;
  });

  group('WaitingRoomScreen Widget Tests', () {
    testWidgets('Displays location when available', (WidgetTester tester) async {
      final provider = await _buildProviderWithClients([
        {
          'id': 'client-1',
          'name': 'Sam',
          'lat': 51.5074,
          'lng': -0.1278,
          'created_at': '2024-01-01T10:00:00Z',
          'arrival_time': '2024-01-01T10:00:00Z',
          'priority': 1,
          'status': 'waiting',
          'is_synced': 1,
        },
      ]);

      await tester.pumpWidget(_wrapWithProviders(provider));
      await tester.pumpAndSettle();

      expect(find.text('Sam'), findsOneWidget);
      expect(find.textContaining('51.5074'), findsOneWidget);
      expect(find.textContaining('-0.1278'), findsOneWidget);
    });

    testWidgets('Displays "Location not captured" when lat is null', (WidgetTester tester) async {
      final provider = await _buildProviderWithClients([
        {
          'id': 'client-2',
          'name': 'Alice',
          'lat': null,
          'lng': null,
          'created_at': '2024-01-01T10:05:00Z',
          'arrival_time': '2024-01-01T10:05:00Z',
          'priority': 0,
          'status': 'waiting',
          'is_synced': 0,
        },
      ]);

      await tester.pumpWidget(_wrapWithProviders(provider));
      await tester.pumpAndSettle();

      expect(find.text('Alice'), findsOneWidget);
      expect(find.text('📍 Location not captured'), findsOneWidget);
    });

    testWidgets('Shows sync status icons correctly', (WidgetTester tester) async {
      final provider = await _buildProviderWithClients([
        {
          'id': 'synced-1',
          'name': 'Synced Client',
          'lat': 40.71,
          'lng': -74.00,
          'created_at': '2024-01-01T09:00:00Z',
          'arrival_time': '2024-01-01T09:00:00Z',
          'priority': 0,
          'status': 'waiting',
          'is_synced': 1,
        },
        {
          'id': 'unsynced-1',
          'name': 'Unsynced Client',
          'lat': 40.72,
          'lng': -74.01,
          'created_at': '2024-01-01T09:05:00Z',
          'arrival_time': '2024-01-01T09:05:00Z',
          'priority': 0,
          'status': 'waiting',
          'is_synced': 0,
        },
      ]);

      await tester.pumpWidget(_wrapWithProviders(provider));
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.cloud_done), findsOneWidget);
      expect(find.byIcon(Icons.cloud_off), findsOneWidget);
    });

    testWidgets('Basic UI elements are present', (WidgetTester tester) async {
      final provider = await _buildProviderWithClients([]);

      await tester.pumpWidget(_wrapWithProviders(provider));
      await tester.pumpAndSettle();

      expect(find.text('Waiting Room'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('Add'), findsOneWidget);
      expect(find.text('Call Next'), findsOneWidget);
    });
  });
}
