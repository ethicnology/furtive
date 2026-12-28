import 'map_remote_data_source.dart';
import 'package:preferences/preferences.dart';

/// Resolves the map style to render with, combining the stored preferences
/// (theme, UI locale, tile opt-out) with the configured basemap style.
///
/// Kept as a use case — unlike the pass-through ones that were deleted — because
/// it genuinely orchestrates two sources. The former `MapRepository` sat between
/// this and [MapRemoteDataSource] doing nothing but forwarding three fields, so
/// it was dissolved into here.
///
/// Returns null if the style host was disabled at build time or the user opted
/// out of tile fetches. The default basemap does not require an API key.
class GetMapStyleUrlUseCase {
  GetMapStyleUrlUseCase({
    MapRemoteDataSource? remote,
    PreferencesRepository? preferences,
  }) : _remote = remote ?? MapRemoteDataSource(),
       _preferences = preferences ?? PreferencesRepository();

  final MapRemoteDataSource _remote;
  final PreferencesRepository _preferences;

  Future<String?> call() async {
    final preferences = await _preferences.fetch();
    return _remote.getStyleUrl(
      // Map label language is derived from the UI locale (or the device locale
      // when there is no override). The dedicated "Map Language" picker is
      // gone — two language settings were redundant.
      theme: preferences.mapTheme,
      userLocaleTag: preferences.uiLocale,
      tilesEnabled: preferences.mapTilesEnabled,
    );
  }
}
