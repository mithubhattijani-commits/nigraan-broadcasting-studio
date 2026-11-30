import 'broadcast_service.dart';

class SystemHealthService {
  final BroadcastService broadcast;

  SystemHealthService(this.broadcast);

  Future<Map<String, dynamic>> checkAll() async {
    final results = <String, dynamic>{};

    try {
      results['server'] = await broadcast.getHealth();
    } catch (e) {
      results['server'] = {
        'success': false,
        'error': e.toString(),
      };
    }

    try {
      results['broadcast'] = await broadcast.getStatus();
    } catch (e) {
      results['broadcast'] = {
        'success': false,
        'error': e.toString(),
      };
    }

    try {
      results['destinations'] =
          await broadcast.getDestinations();
    } catch (e) {
      results['destinations'] = {
        'success': false,
        'error': e.toString(),
      };
    }

    return results;
  }
}
