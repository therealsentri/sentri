import 'package:flutter/foundation.dart';

/// Build-time configuration. Nothing secret lives in the app.
///
///   flutter run --dart-define=API_BASE_URL=http://10.0.0.2:8080
///
/// 10.0.2.2 is the host machine as seen from the Android emulator.
class AppConfig {
  // v91: api.sentri.com.ng is the PRIMARY address (Cloudflare worker ->
  // Railway). The Railway app's own address is the fallback: it serves the
  // SAME database, and on 16 Dec MTN blackholed the Cloudflare edge IPs for
  // the domain while railway.app answered directly (135 ms, 0% loss).
  // onrender.com is gone from the list: it is blocked on Nigerian mobile data
  // and it ran the old memory-store backend - a fallback that answers with a
  // different database would create split-brain accounts.
  static const apiBaseUrl = String.fromEnvironment('API_BASE_URL', defaultValue: 'https://api.sentri.com.ng');
  /// Comma list of addresses for the same server, tried in order when the
  /// primary cannot be reached at all (network-level failure only).
  static const apiFallbackUrls = String.fromEnvironment('API_FALLBACK_URLS', defaultValue: 'https://sentri-api-production.up.railway.app,https://8082-agrik3wz2d2evh3zgbulpa6yuy.instabox.tech');
  /// The server address to use. A release build refuses anything that is not HTTPS, so a mistake in the build
  /// settings can never send phone numbers or locations over an open connection.
  static String get safeApiBaseUrl {
    if (kReleaseMode && !apiBaseUrl.startsWith('https://')) {
      throw StateError('API_BASE_URL must start with https:// in a release build');
    }
    return apiBaseUrl;
  }

  static const defaultCountryCode = String.fromEnvironment('DEFAULT_COUNTRY_CODE', defaultValue: '234');

  /// Map tiles. The public OSM server is for development only (its usage policy forbids heavy use);
  /// point this at your own tile server or a paid provider for release.
  // Detailed CARTO Voyager tiles (with labels) — the original "Standard" look,
  // not the flat OSM raster. The keyed endpoint is the same one MapScreen uses.
  static const tileUrl = String.fromEnvironment('TILE_URL', defaultValue: 'https://basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}.png?key=cb1_50g5_1_3ee8841be5e9f8c4341efbe3');

  /// Cancel window shown to the user. Must match the server's CANCEL_WINDOW_MS.
  static const cancelWindow = Duration(seconds: 5);
}
