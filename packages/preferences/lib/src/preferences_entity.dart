import 'package:activity_profile/activity_profile.dart';
import 'package:dart_mappable/dart_mappable.dart';

part 'preferences_entity.mapper.dart';

/// Preserves stored theme names, including flavors available only with custom styles.
enum MapThemeEntity { light, dark, white, grayscale, black }

/// Distances offered by the map-marker slider. The stored value is the actual
/// interval rather than the slider index so it remains meaningful if the UI is
/// reordered later. Zero disables milestone markers.
const mapMilestoneIntervalOptionsKm = <int>[0, 1, 5, 10, 50, 100, 500, 1000];

@MappableClass()
class PreferencesEntity with PreferencesEntityMappable {
  final MapThemeEntity mapTheme;
  final bool hasCompletedOnboarding;
  // null = follow device locale; BCP-47 code overrides the system locale.
  final String? uiLocale;
  // Last app version the user dismissed the changelog for. null = fresh
  // install (the onboarding wizard stamps the current version on finish);
  // the schema-v2 migration back-fills upgrading users with the '0.0.0'
  // sentinel so the post-upgrade changelog shows once.
  final String? lastShownChangelogVersion;
  // Whether basemap resources may be fetched. Defaults to true; turning it
  // off renders a tileless map with zero tile requests, regardless of the
  // configured host. See preferences_table.dart.
  final bool mapTilesEnabled;
  // Whether the app may show on top of the Android lock screen. Defaults
  // to true (today's behaviour). See preferences_table.dart.
  final bool showOnLockScreen;
  // false = floating map controls on the right (default). See
  // preferences_table.dart.
  final bool mapControlsOnLeft;
  // Distance between numbered route markers. Zero disables them.
  final int mapMilestoneIntervalKm;
  // Activity type preselected on the record screen — the last one recorded.
  final ActivityTypeEntity lastActivityType;
  // Sampling density relative to the activity profile's own default.
  final RecordingDetailEntity recordingDetail;

  PreferencesEntity({
    required this.mapTheme,
    // Required (no default) so callers can't silently reset it to false.
    // Caused a regression: PreferencesPage rebuilt the entity by hand and
    // omitted this field, writing false back to DB → wizard reappeared.
    required this.hasCompletedOnboarding,
    this.uiLocale,
    this.lastShownChangelogVersion,
    this.mapTilesEnabled = true,
    this.showOnLockScreen = true,
    this.mapControlsOnLeft = false,
    this.mapMilestoneIntervalKm = 1,
    this.lastActivityType = ActivityTypeEntity.walk,
    this.recordingDetail = RecordingDetailEntity.balanced,
  });
}
