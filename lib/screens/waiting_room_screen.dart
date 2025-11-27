import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:provider/provider.dart';
import 'package:waiting_room_app_5/queue_provider.dart';
import 'package:waiting_room_app_5/connectivity_service.dart';

class WaitingRoomScreen extends StatefulWidget {
  final String? roomId;
  final String? roomName;

  const WaitingRoomScreen({Key? key, this.roomId, this.roomName}) : super(key: key);

  @override
  State<WaitingRoomScreen> createState() => _WaitingRoomScreenState();
}

class _WaitingRoomScreenState extends State<WaitingRoomScreen> {
  final TextEditingController _nameController = TextEditingController();
  final FlutterTts _tts = FlutterTts();
  Map<String, dynamic>? _currentAnnouncement;
  bool _isAnnouncing = false;

  @override
  void initState() {
    super.initState();
    _configureTts();
    // Load room clients when screen is initialized
    if (widget.roomId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Provider.of<QueueProvider>(context, listen: false).loadRoomClients(widget.roomId!);
      });
    }
  }

  @override
  void dispose() {
    _nameController.dispose();
    _tts.stop();
    super.dispose();
  }

  Future<void> _configureTts() async {
    await _tts.setLanguage('fr-FR');
    await _tts.setSpeechRate(0.9);
    await _tts.awaitSpeakCompletion(true);
  }

  Future<void> _handleCallNext(BuildContext context) async {
    if (_isAnnouncing) return;

    setState(() {
      _isAnnouncing = true;
    });

    final provider = context.read<QueueProvider>();
    try {
      final nextClient = await provider.callNextClient(roomId: widget.roomId);
      if (!mounted) return;
      if (nextClient == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Aucun patient en attente pour cette salle.')),
        );
        return;
      }

      setState(() {
        _currentAnnouncement = nextClient;
      });

      final name = nextClient['name'] ?? 'Patient';
      final message = 'Patient $name, veuillez vous présenter au guichet.';

      await SystemSound.play(SystemSoundType.alert);
      await _tts.stop();
      await _tts.speak(message);

      _scheduleAnnouncementClear(nextClient['id'] as String?);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Erreur lors de l\'annonce: $e')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isAnnouncing = false;
        });
      }
    }
  }

  void _scheduleAnnouncementClear(String? clientId) {
    if (clientId == null) return;
    Future.delayed(const Duration(seconds: 12), () {
      if (!mounted) return;
      if (_currentAnnouncement?['id'] == clientId) {
        setState(() {
          _currentAnnouncement = null;
        });
      }
    });
  }

  Widget _buildAnnouncementBanner() {
    if (_currentAnnouncement == null) {
      return const SizedBox.shrink();
    }

    final client = _currentAnnouncement!;
    final name = client['name'] ?? 'Patient';
    final priority = client['priority'] ?? 0;

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      child: Card(
        key: ValueKey(client['id']),
        color: Colors.indigo.shade50,
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: ListTile(
          leading: const Icon(Icons.volume_up, color: Colors.indigo),
          title: Text(
            'Appel en cours',
            style: TextStyle(
              color: Colors.indigo.shade700,
              fontWeight: FontWeight.bold,
            ),
          ),
          subtitle: Text(
            '$name • Priorité $priority',
            style: const TextStyle(fontSize: 16),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final provider = Provider.of<QueueProvider>(context);
    final connectivityService = context.watch<ConnectivityService>();
    final hasWaitingClients = provider.clients.any(
      (client) => ((client['status'] ?? 'waiting').toString().toLowerCase() == 'waiting'),
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.roomName ?? 'Waiting Room'),
        actions: [
          if (provider.isSyncing)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: Center(child: Text('Syncing...')),
            )
        ],
      ),
      body: Column(
        children: [
          // Connectivity banner
          if (!connectivityService.isOnline)
            Container(
              padding: const EdgeInsets.all(8),
              color: Colors.red[800],
              child: const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.cloud_off, color: Colors.white, size: 16),
                  SizedBox(width: 8),
                  Text(
                    'Offline Mode - Data will sync when connected.',
                    style: TextStyle(color: Colors.white),
                  ),
                ],
              ),
            ),
          // Add client form
          Padding(
            padding: const EdgeInsets.all(8.0),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _nameController,
                    decoration: const InputDecoration(
                      labelText: 'Name',
                    ),
                  ),
                ),
                ElevatedButton(
                  onPressed: () async {
                    final name = _nameController.text.trim();
                    if (name.isEmpty) return;
                    await provider.addClient(name, roomId: widget.roomId);
                    _nameController.clear();
                  },
                  child: const Text('Add'),
                )
              ],
            ),
          ),
          _buildAnnouncementBanner(),
          // Clients list
          Expanded(
            child: ListView.builder(
              itemCount: provider.clients.length,
              itemBuilder: (context, index) {
                final c = provider.clients[index];
                final lat = c['lat'];
                final lng = c['lng'];
                final priority = c['priority'] ?? 0;
                final status = (c['status'] ?? 'waiting').toString();
                final isCalled = status.toLowerCase() == 'called';

                return ListTile(
                  tileColor: isCalled ? Colors.green.shade50 : null,
                  title: Text(c['name'] ?? 'Unknown'),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        lat == null
                            ? '📍 Location not captured'
                            : '📍 ${lat.toStringAsFixed(4)}, ${lng.toStringAsFixed(4)}',
                      ),
                      Text(
                        'Priorité $priority • ${isCalled ? 'Appelé' : 'En attente'}',
                        style: TextStyle(
                          color: isCalled ? Colors.green.shade700 : Colors.grey[700],
                        ),
                      ),
                    ],
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Chip(
                        label: Text('P$priority'),
                        backgroundColor: Colors.blueGrey.shade50,
                      ),
                      const SizedBox(width: 8),
                      // 🌩️ Sync status icon
                      Icon(
                        c['is_synced'] == 1 ? Icons.cloud_done : Icons.cloud_off,
                        color: c['is_synced'] == 1 ? Colors.green : Colors.grey,
                      ),
                      const SizedBox(width: 8),
                      // 🗑️ Delete icon
                      IconButton(
                        icon: const Icon(Icons.delete, color: Colors.red),
                        onPressed: () async {
                          // Confirm before deleting
                          final confirm = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('Delete client?'),
                              content: Text('Are you sure you want to remove "${c['name']}"?'),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel'),
                                ),
                                ElevatedButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
                                  child: const Text('Delete'),
                                ),
                              ],
                            ),
                          );

                          if (confirm == true) {
                            await provider.deleteClient(c['id']);
                          }
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          SafeArea(
            minimum: const EdgeInsets.all(12),
            child: SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: _isAnnouncing || !hasWaitingClients ? null : () => _handleCallNext(context),
                icon: _isAnnouncing
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.campaign),
                label: Text(_isAnnouncing ? 'Annonce en cours...' : 'Call Next'),
                style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
              ),
            ),
          )
        ],
      ),
    );
  }
}
