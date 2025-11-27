import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

class ConnectivityService extends ChangeNotifier {
  bool _isOnline;
  final bool _monitorConnectivity;

  bool get isOnline => _isOnline;

  ConnectivityService({
    bool initialStatus = false,
    bool enableMonitoring = true,
  })  : _isOnline = initialStatus,
        _monitorConnectivity = enableMonitoring {
    if (_monitorConnectivity) {
      _checkConnectivity();
      Connectivity().onConnectivityChanged.listen(_updateConnectionStatus);
    }
  }

  Future<void> _checkConnectivity() async {
    if (!_monitorConnectivity) return;
    final result = await Connectivity().checkConnectivity();
    _updateConnectionStatus(result);
  }

  void _updateConnectionStatus(ConnectivityResult result) {
    final newStatus = result != ConnectivityResult.none;
    if (_isOnline != newStatus) {
      _isOnline = newStatus;
      notifyListeners();
      // The QueueProvider will listen for this to trigger resync
    }
  }
}


