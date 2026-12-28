import 'package:drift/native.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:activities/testing.dart';
import 'package:furtive/features/permissions/bloc/permissions_bloc.dart';
import 'package:furtive/features/permissions/pages/permissions_page.dart';
import 'package:furtive/features/permissions/permission_entity.dart';
import 'package:furtive/features/permissions/permission_repository.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ui_kit/ui_kit.dart';

class _GrantedPermissions extends PermissionRepository {
  @override
  Future<List<PermissionEntity>> getPermissions() async => [
    PermissionEntity(
      name: 'Location',
      description: '',
      permission: Permission.locationWhenInUse,
      isGranted: true,
      isPermanentlyDenied: false,
      isOptional: false,
    ),
  ];
}

void main() {
  testWidgets('Continue returns to the existing settings route', (
    tester,
  ) async {
    final db = LocalDatabase.forTesting(NativeDatabase.memory());
    LocalDatabase.installSharedForTesting(db);
    final bloc = PermissionsBloc(permissions: _GrantedPermissions());
    addTearDown(() async {
      await bloc.close();
      await db.close();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: appTheme,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              child: const Text('Open permissions'),
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (routeContext) => BlocProvider.value(
                    value: bloc,
                    child: PermissionsPage(
                      // What settings asks for: come back here.
                      onContinue: () async => Navigator.of(routeContext).pop(),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open permissions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Open permissions').hitTestable(), findsOneWidget);
    expect(find.byType(PermissionsPage), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
