import 'package:material_ui/material_ui.dart';
import 'package:furtive/app/global.dart';
import 'package:ui_kit/ui_kit.dart';

class AppVersionWidget extends StatelessWidget {
  const AppVersionWidget({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: SelectableText(
          "version ${Global.app.version}+${Global.app.buildNumber}",
          style: const TextStyle(
            color: kTextMuted,
            fontFeatures: kTabularFigures,
          ),
        ),
      ),
    );
  }
}
