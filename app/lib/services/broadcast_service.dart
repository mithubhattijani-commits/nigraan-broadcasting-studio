import 'api_client.dart';

class BroadcastService {
  final ApiClient api;

  BroadcastService(this.api);

  /// Starts the broadcast. [privacy] is one of `public` /
  /// `unlisted` / `private` (v1.0.1, contract §4.6); the old
  /// zero-argument call keeps working (default `"public"`).
  /// The response carries `privacyApplied` + `privacyMessage` —
  /// the dashboard shows `privacyMessage` verbatim and never
  /// claims privacy was applied unless `privacyApplied == true`.
  Future<Map<String, dynamic>> start({String privacy = 'public'}) async {
    return api.post('/api/broadcast/start', body: {'privacy': privacy});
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

  /// Live preview snapshot (v1.0.2 contract §3): GET
  /// /api/broadcast/preview returns the current program output as
  /// a JPEG, with `X-Preview-At` / `X-Preview-State` headers.
  /// Throws on 503 (no frame can be produced) — the caller shows
  /// that honest error, never a stale picture.
  Future<BroadcastPreview> getPreview() async {
    return api.getBytes('/api/broadcast/preview');
  }

  /// Starts breaking news on the live stream (v1.0.1, contract
  /// §3.2): `mediaIds` are server media-library ids (1–10),
  /// `introMediaId` is played once first (null = no intro),
  /// `repeat` is 1–10. Thin wrapper over ApiClient, same as
  /// [start]/[stop]/[getStatus].
  Future<Map<String, dynamic>> startBreaking({
    required List<String> mediaIds,
    String? introMediaId,
    int repeat = 1,
  }) async {
    return api.post('/api/breaking/start', body: {
      'mediaIds': mediaIds,
      'introMediaId': introMediaId,
      'repeat': repeat,
    });
  }

  /// Stops breaking news and resumes the playlist loop
  /// (contract §3.3). Idempotent — safe to call when nothing is
  /// breaking.
  Future<Map<String, dynamic>> stopBreaking() async {
    return api.post('/api/breaking/stop');
  }

  /// Current breaking state (contract §3.4): `active`, `status`
  /// (`idle` | `playing`), `mediaIds`, `introMediaId`, `repeat`,
  /// `currentRepeat`, `startedAt`.
  Future<Map<String, dynamic>> getBreakingStatus() async {
    return api.get('/api/breaking/status');
  }
}
