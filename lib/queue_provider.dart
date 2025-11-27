import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'local_queue_service.dart';
import 'geolocation_service.dart';
import 'connectivity_service.dart';
import 'location_utils.dart';

class QueueProvider extends ChangeNotifier {
  final SupabaseClient? _supabase;
  final LocalQueueService _localDb;
  final GeolocationService _geoService;
  final ConnectivityService? _connectivityService;
  final bool _enableRemoteSync;
  List<Map<String, dynamic>> _clients = [];
  List<Map<String, dynamic>> _rooms = [];
  bool _isSyncing = false;
  RealtimeChannel? _subscription;
  String? _currentRoomId;
  bool _wasOffline = false;

  List<Map<String, dynamic>> get clients => _clients;
  List<Map<String, dynamic>> get rooms => _rooms;
  bool get isSyncing => _isSyncing;
  String? get currentRoomId => _currentRoomId;

  QueueProvider({
    LocalQueueService? localDb,
    GeolocationService? geoService,
    ConnectivityService? connectivityService,
    bool enableRemoteSync = true,
    SupabaseClient? supabaseClient,
  })  : _localDb = localDb ?? LocalQueueService(),
        _geoService = geoService ?? GeolocationService(),
        _connectivityService = connectivityService,
        _supabase = enableRemoteSync
            ? (supabaseClient ?? Supabase.instance.client)
            : supabaseClient,
        _enableRemoteSync = enableRemoteSync {
    assert(
      !_enableRemoteSync || _supabase != null,
      'Supabase client must be provided when remote sync is enabled.',
    );
    // Listen to connectivity changes
    _connectivityService?.addListener(_onConnectivityChanged);
  }

  Map<String, dynamic> _normalizeClient(Map<String, dynamic> raw, {int? isSyncedOverride}) {
    final normalized = Map<String, dynamic>.from(raw);
    if (isSyncedOverride != null) {
      normalized['is_synced'] = isSyncedOverride;
    } else if (normalized['is_synced'] == null) {
      normalized['is_synced'] = 0;
    }

    final priorityValue = normalized['priority'];
    normalized['priority'] = priorityValue is num
        ? priorityValue.toInt()
        : int.tryParse(priorityValue?.toString() ?? '') ?? 0;

    final status = (normalized['status'] as String?)?.trim();
    normalized['status'] = status?.isNotEmpty == true ? status : 'waiting';

    normalized['arrival_time'] ??= normalized['created_at'];
    normalized.putIfAbsent('last_announced_at', () => null);

    return normalized;
  }

  List<Map<String, dynamic>> _filterAndSortClients(
    List<Map<String, dynamic>> source, {
    String? roomId,
  }) {
    final filtered = roomId == null
        ? List<Map<String, dynamic>>.from(source)
        : source.where((c) => c['waiting_room_id'] == roomId).map((c) => Map<String, dynamic>.from(c)).toList();
    filtered.sort(_clientComparator);
    return filtered;
  }

  int _clientComparator(Map<String, dynamic> a, Map<String, dynamic> b) {
    final priorityDiff = (_priorityValue(b) - _priorityValue(a));
    if (priorityDiff != 0) return priorityDiff;

    final dateDiff = _parseDate(a['arrival_time']).compareTo(_parseDate(b['arrival_time']));
    if (dateDiff != 0) return dateDiff;

    return _parseDate(a['created_at']).compareTo(_parseDate(b['created_at']));
  }

  int _priorityValue(Map<String, dynamic> client) {
    final priority = client['priority'];
    if (priority is num) return priority.toInt();
    return int.tryParse(priority?.toString() ?? '') ?? 0;
  }

  String _statusValue(Map<String, dynamic> client) {
    final status = (client['status'] as String?)?.toLowerCase().trim();
    if (status == null || status.isEmpty) return 'waiting';
    return status;
  }

  DateTime _parseDate(dynamic value) {
    if (value is DateTime) return value;
    if (value is String) {
      return DateTime.tryParse(value) ?? DateTime.fromMillisecondsSinceEpoch(0);
    }
    return DateTime.fromMillisecondsSinceEpoch(0);
  }

  void _onConnectivityChanged() {
    if (_connectivityService != null) {
      final isOnline = _connectivityService!.isOnline;
      if (_wasOffline && isOnline) {
        // Just came back online, trigger sync
        unawaited(_syncLocalToRemote());
      }
      _wasOffline = !isOnline;
    }
  }

  @override
  void dispose() {
    _connectivityService?.removeListener(_onConnectivityChanged);
    _subscription?.unsubscribe();
    super.dispose();
  }
  Future<void> initialize() async {
    await fetchWaitingRooms();
    await _loadQueue();
  }

  Future<void> fetchWaitingRooms() async {
    if (!_enableRemoteSync || _supabase == null) return;
    try {
      final supabase = _supabase!;
      final response = await supabase.from('waiting_rooms').select();
      _rooms = List<Map<String, dynamic>>.from(response);
      notifyListeners();
    } catch (e) {
      debugPrint('Error fetching waiting rooms: $e');
    }
  }

  Future<String?> _findNearestRoom(double clientLat, double clientLng) async {
    if (_rooms.isEmpty) await fetchWaitingRooms();
    if (_rooms.isEmpty) return null;

    double minDistance = double.infinity;
    String? nearestRoomId;

    for (var room in _rooms) {
      final roomLat = room['latitude'] as double?;
      final roomLng = room['longitude'] as double?;
      if (roomLat == null || roomLng == null) continue;

      final distance = calculateDistance(clientLat, clientLng, roomLat, roomLng);
      if (distance < minDistance) {
        minDistance = distance;
        nearestRoomId = room['id'] as String?;
      }
    }

    return nearestRoomId;
  }

  Future<void> _loadQueue({String? roomId}) async {
    // Load local DB immediately
    final localData = await _localDb.getClients();
    _clients = _filterAndSortClients(
      localData.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
      roomId: roomId ?? _currentRoomId,
    );
    notifyListeners();

    // Try to fetch from remote if online
    final supabase = _supabase;
    final shouldFetchRemote = (_connectivityService?.isOnline ?? true) && _enableRemoteSync && supabase != null;
    if (shouldFetchRemote) {
      try {
        var query = supabase.from('clients').select();
        if (roomId != null) {
          query = query.eq('waiting_room_id', roomId);
        }
        final remoteClients = await query;
        final remoteList = List<Map<String, dynamic>>.from(remoteClients);
        
        // Update local DB with remote data
        for (var client in remoteList) {
          final clientWithSync = _normalizeClient(Map<String, dynamic>.from(client), isSyncedOverride: 1);
          await _localDb.insertClientLocally(clientWithSync);
        }
        
        // Reload from local DB
        final refreshed = await _localDb.getClients();
        _clients = _filterAndSortClients(
          refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
          roomId: roomId ?? _currentRoomId,
        );
        notifyListeners();
      } catch (e) {
        debugPrint('Error fetching remote clients: $e');
      }
    }

    // Try syncing local to remote
    unawaited(_syncLocalToRemote());
    
    // Subscribe to realtime
    if (_enableRemoteSync && _supabase != null) {
      if (roomId != null) {
        subscribeToRoom(roomId);
      } else {
        _setupRealtimeSubscription();
      }
    }
  }
  Future<void> _syncLocalToRemote() async {
    if (_isSyncing) return;
    final supabase = _supabase;
    if (!_enableRemoteSync || supabase == null) return;
    
    // Check connectivity before syncing
    final isOnline = _connectivityService?.isOnline ?? true;
    if (!isOnline) {
      debugPrint('⏸️ Skipping sync - offline');
      return;
    }
    
    _isSyncing = true;
    notifyListeners();

    try {
      final unsynced = await _localDb.getUnsyncedClients();
      debugPrint('🔄 Starting sync: ${unsynced.length} unsynced clients');

      for (var client in unsynced) {
        try {
          debugPrint('📤 Preparing to sync client: ${client['id']}');

          final remoteClient = Map<String, dynamic>.from(client)..remove('is_synced');
          debugPrint('📦 Data to send: ${remoteClient['name']}');

          // Perform upsert
          debugPrint('🚀 Sending to Supabase...');
          await supabase.from('clients').upsert(remoteClient);
          debugPrint('✅ Upsert successful for ${client['id']}');

          // Mark as synced locally
          await _localDb.markClientAsSynced(client['id'] as String);
          debugPrint('🎯 Client ${client['id']} fully synced');

        } catch (e) {
          debugPrint('❌ Sync failed for ${client['id']}: $e');
          if (e is PostgrestException) {
            debugPrint('📋 Supabase error details: ${e.message}');
            debugPrint('🔧 Error code: ${e.code}');
            debugPrint('📝 Details: ${e.details}');
            debugPrint('🛠️ Hint: ${e.hint}');
          }
          // If sync fails due to connectivity, break the loop
          if (!(_connectivityService?.isOnline ?? true)) {
            debugPrint('⏸️ Sync interrupted - went offline');
            break;
          }
        }
      }
      
      // Reload clients after sync, filtering by current room if needed
      final syncedData = await _localDb.getClients();
      _clients = _filterAndSortClients(
        syncedData.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
        roomId: _currentRoomId,
      );
    } catch (e) {
      debugPrint('💥 General sync error: $e');
    } finally {
      _isSyncing = false;
      notifyListeners();
      debugPrint('🔄 Sync process completed');
    }
  }

  Future<void> addClient(String name, {String? roomId}) async {
    final position = await _geoService.getCurrentPosition();
    final clientLat = position?.latitude ?? 0.0;
    final clientLng = position?.longitude ?? 0.0;
    final nowIso = DateTime.now().toIso8601String();

    // Find nearest room if roomId not provided
    String? assignedRoomId = roomId ?? await _findNearestRoom(clientLat, clientLng);

    // Check if room was found before inserting
    if (assignedRoomId == null) {
      debugPrint('No room found for client');
      return;
    }

    final newClient = _normalizeClient({
      'id': const Uuid().v4(),
      'name': name,
      'lat': clientLat,
      'lng': clientLng,
      'created_at': nowIso,
      'arrival_time': nowIso,
      'is_synced': 0,
      'waiting_room_id': assignedRoomId,
      'priority': 0,
      'status': 'waiting',
      'last_announced_at': null,
    });

    // Save locally
    await _localDb.insertClientLocally(newClient);
    // Update UI (only if viewing this room or all rooms)
    if (_currentRoomId == null || _currentRoomId == assignedRoomId) {
      final updatedList = List<Map<String, dynamic>>.from(_clients)..add(newClient);
      _clients = _filterAndSortClients(updatedList, roomId: _currentRoomId);
      notifyListeners();
    }

    // Fire-and-forget sync
    if (_enableRemoteSync) {
      unawaited(_syncLocalToRemote());
    }
  }

  Future<void> deleteClient(String id) async {
    // 1️⃣ Remove from local database
    await _localDb.deleteClientLocally(id);

    // 2️⃣ Update in-memory list
    _clients = List<Map<String, dynamic>>.from(_clients)
      ..removeWhere((client) => client['id'] == id);

    // 3️⃣ Notify UI
    notifyListeners();

    // 4️⃣ Try to delete from remote if online
    final supabase = _supabase;
    final isOnline = (_connectivityService?.isOnline ?? true) && _enableRemoteSync && supabase != null;
    if (isOnline && supabase != null) {
      try {
        await supabase.from('clients').delete().eq('id', id);
        debugPrint('✅ Client deleted from remote: $id');
      } catch (e) {
        debugPrint('❌ Error deleting client from remote: $e');
        // If remote delete fails, we'll try to sync later
      }
    }
  }

  Future<Map<String, dynamic>?> callNextClient({String? roomId}) async {
    final targetRoomId = roomId ?? _currentRoomId;
    if (targetRoomId == null) {
      debugPrint('CallNext requested without a room selection.');
      return null;
    }

    final waitingClients = _clients
        .where((client) =>
            client['waiting_room_id'] == targetRoomId && _statusValue(client) == 'waiting')
        .map((c) => Map<String, dynamic>.from(c))
        .toList();

    if (waitingClients.isEmpty) {
      return null;
    }

    waitingClients.sort(_clientComparator);
    final selectedClient = waitingClients.first;
    final announcementTime = DateTime.now().toIso8601String();

    selectedClient['status'] = 'called';
    selectedClient['last_announced_at'] = announcementTime;

    final allowRemoteUpdate = (_connectivityService?.isOnline ?? true) && _enableRemoteSync && _supabase != null;
    if (allowRemoteUpdate) {
      try {
        await updateRemoteClientStatus(
          selectedClient['id'] as String,
          'called',
          announcementTime,
        );
        selectedClient['is_synced'] = 1;
      } catch (e) {
        debugPrint('Error updating remote client status: $e');
        selectedClient['is_synced'] = 0;
      }
    } else {
      selectedClient['is_synced'] = 0;
    }

    await _localDb.insertClientLocally(selectedClient);

    final refreshed = await _localDb.getClients();
    _clients = _filterAndSortClients(
      refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
      roomId: _currentRoomId,
    );
    notifyListeners();

    if (!allowRemoteUpdate && _enableRemoteSync) {
      unawaited(_syncLocalToRemote());
    }

    return selectedClient;
  }

  @visibleForTesting
  Future<void> refreshFromLocalOnly({String? roomId}) async {
    final localData = await _localDb.getClients();
    final effectiveRoomId = roomId ?? _currentRoomId;
    if (roomId != null) {
      _currentRoomId = roomId;
    }
    _clients = _filterAndSortClients(
      localData.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
      roomId: effectiveRoomId,
    );
  }

  @visibleForTesting
  void replaceClientsForTest(List<Map<String, dynamic>> clients, {String? roomId}) {
    if (roomId != null) {
      _currentRoomId = roomId;
    }
    _clients = _filterAndSortClients(
      clients.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
      roomId: _currentRoomId,
    );
    notifyListeners();
  }

  @visibleForTesting
  Future<void> updateRemoteClientStatus(String clientId, String status, String announcedAt) {
    final supabase = _supabase;
    if (supabase == null) {
      throw StateError('Supabase client not available for remote update');
    }
    return supabase
        .from('clients')
        .update({
          'status': status,
          'last_announced_at': announcedAt,
        })
        .eq('id', clientId);
  }


  void subscribeToRoom(String roomId) {
    if (_supabase == null) return;
    final supabase = _supabase;
    if (supabase == null) return;
    _currentRoomId = roomId;
    // Cancel old subscription
    _subscription?.unsubscribe();

    try {
      final channel = supabase.channel('public:clients:$roomId');

      channel.onPostgresChanges(
        event: PostgresChangeEvent.insert,
        schema: 'public',
        table: 'clients',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'waiting_room_id',
          value: roomId,
        ),
        callback: (payload) async {
          debugPrint('📡 New client inserted in room $roomId: ${payload.newRecord}');
          // Save to local DB
          final clientData = _normalizeClient(
            Map<String, dynamic>.from(payload.newRecord),
            isSyncedOverride: 1,
          );
          await _localDb.insertClientLocally(clientData);
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: roomId,
          );
          notifyListeners();
        },
      );

      channel.onPostgresChanges(
        event: PostgresChangeEvent.delete,
        schema: 'public',
        table: 'clients',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'waiting_room_id',
          value: roomId,
        ),
        callback: (payload) async {
          debugPrint('📡 Client deleted from room $roomId: ${payload.oldRecord}');
          // Remove from local DB
          final clientId = payload.oldRecord['id'] as String?;
          if (clientId != null) {
            await _localDb.deleteClientLocally(clientId);
          }
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: roomId,
          );
          notifyListeners();
        },
      );

      channel.onPostgresChanges(
        event: PostgresChangeEvent.update,
        schema: 'public',
        table: 'clients',
        filter: PostgresChangeFilter(
          type: PostgresChangeFilterType.eq,
          column: 'waiting_room_id',
          value: roomId,
        ),
        callback: (payload) async {
          debugPrint('📡 Client updated in room $roomId: ${payload.newRecord}');
          // Update local DB
          final clientData = _normalizeClient(
            Map<String, dynamic>.from(payload.newRecord),
            isSyncedOverride: 1,
          );
          await _localDb.insertClientLocally(clientData);
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: roomId,
          );
          notifyListeners();
        },
      );

      _subscription = channel;
      channel.subscribe();
    } catch (e) {
      debugPrint('Realtime subscription error: $e');
    }
  }

  void _setupRealtimeSubscription() {
    final supabase = _supabase;
    if (supabase == null) return;
    try {
      final channel = supabase.channel('public:clients');

      channel.onPostgresChanges(
        event: PostgresChangeEvent.insert,
        schema: 'public',
        table: 'clients',
        callback: (payload) async {
          debugPrint('📡 New client inserted: ${payload.newRecord}');
          // Save to local DB
          final clientData = _normalizeClient(
            Map<String, dynamic>.from(payload.newRecord),
            isSyncedOverride: 1,
          );
          await _localDb.insertClientLocally(clientData);
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: _currentRoomId,
          );
          notifyListeners();
        },
      );

      channel.onPostgresChanges(
        event: PostgresChangeEvent.delete,
        schema: 'public',
        table: 'clients',
        callback: (payload) async {
          debugPrint('📡 Client deleted: ${payload.oldRecord}');
          // Remove from local DB
          final clientId = payload.oldRecord['id'] as String?;
          if (clientId != null) {
            await _localDb.deleteClientLocally(clientId);
          }
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: _currentRoomId,
          );
          notifyListeners();
        },
      );

      channel.onPostgresChanges(
        event: PostgresChangeEvent.update,
        schema: 'public',
        table: 'clients',
        callback: (payload) async {
          debugPrint('📡 Client updated: ${payload.newRecord}');
          // Update local DB
          final clientData = _normalizeClient(
            Map<String, dynamic>.from(payload.newRecord),
            isSyncedOverride: 1,
          );
          await _localDb.insertClientLocally(clientData);
          final refreshed = await _localDb.getClients();
          _clients = _filterAndSortClients(
            refreshed.map((c) => _normalizeClient(Map<String, dynamic>.from(c))).toList(),
            roomId: _currentRoomId,
          );
          notifyListeners();
        },
      );

      _subscription = channel;
      channel.subscribe();
    } catch (e) {
      debugPrint('Realtime subscription error: $e');
    }
  }

  Future<void> loadRoomClients(String roomId) async {
    _currentRoomId = roomId;
    await _loadQueue(roomId: roomId);
  }
}