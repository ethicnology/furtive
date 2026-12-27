/// Which basemap style the map should load, in the reader's language, or
/// none at all.
///
/// The default basemap is keyless. None is a first-class answer, not a failure:
/// both a build configured without a tile host and the Preferences tile opt-out
/// render a functional, tileless map. Every tile request discloses the viewport
/// to the host, and therefore an approximation of where someone is.
library;

export 'src/get_map_style_url_use_case.dart';
export 'src/map_remote_data_source.dart'
    show
        bullMapStyleLabelLanguages,
        defaultBasemapStyleUrlBase,
        normalizeSelectableMapTheme,
        selectableMapThemes;
