import 'api_client.dart';

class BroadcastService {
  final ApiClient api;

  BroadcastService(this.api);

  Future<Map<String, dynamic>> start() async {
    return api.post('/api/broadcast/start');
  }

  Future<Map<String, dynamic>> stop() async {
    return api.post('/api/broadcast/stop');
  }

  Future<Map<String, dynamic>> getStatus() async {
    return api.get('/api/broadcast/status');
  }

  Future<Map<String, dynamic>> getDestinations() async {
    return api.get('/api/broadcast/destinations');
  }

  Future<Map<String, dynamic>> getHealth() async {
    return api.get('/health');
  }
}
