import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:furtive/features/share/live_share_cubit.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:share_plus/share_plus.dart';
import 'package:ui_kit/ui_kit.dart';

/// The live-share control, and everything behind it.
///
/// It used to live in the map page, which is where it is shown but not what
/// it belongs to: the password dialog, the still-active prompt and the error
/// reporting are all this feature's business, and a screen that merely has
/// room for the button had no reason to own them.
///
/// Reachable whether or not a recording is running, since a share can be
/// armed in advance.
class LiveShareControl extends StatelessWidget {
  const LiveShareControl({super.key, this.runOutsideMap});

  final Future<void> Function(Future<void> Function())? runOutsideMap;

  /// The control, or null when this build has no sharing configured.
  ///
  /// Null rather than an empty widget because the caller's layout spaces
  /// around a control that exists; an invisible one would leave a gap.
  static Widget? maybe(
    BuildContext context, {
    Future<void> Function(Future<void> Function())? runOutsideMap,
  }) => context.read<LiveShareCubit>().isConfigured
      ? LiveShareControl(runOutsideMap: runOutsideMap)
      : null;

  @override
  Widget build(BuildContext context) {
    return BlocListener<LiveShareCubit, LiveShareState>(
      listenWhen: (previous, current) =>
          previous.error != current.error && current.error != null,
      listener: (context, state) {
        showSingleSnackBar(
          context,
          SnackBar(
            content: Text(
              AppLocalizations.of(context).shareFailed(state.error!),
            ),
            backgroundColor: kDestructive,
          ),
        );
        context.read<LiveShareCubit>().clearError();
      },
      child: _fab(context, AppLocalizations.of(context)),
    );
  }

  Future<void> _shareLiveLink(
    BuildContext context,
    LiveShareCubit sharing,
    Future<String?> Function() getLink,
  ) async {
    try {
      final link = await getLink();
      if (link == null || !context.mounted || sharing.state.link != link) {
        return;
      }
      final result = await SharePlus.instance.share(ShareParams(text: link));
      if (context.mounted &&
          sharing.state.isActive &&
          (result.status == ShareResultStatus.dismissed ||
              sharing.state.connectedRelays == 0)) {
        _showShareStillActive(context, sharing);
      }
    } catch (error) {
      if (!context.mounted) return;
      if (sharing.state.isActive) {
        _showShareStillActive(context, sharing);
        return;
      }
      showSingleSnackBar(
        context,
        SnackBar(
          content: Text(AppLocalizations.of(context).shareFailed('$error')),
          backgroundColor: kDestructive,
        ),
      );
    }
  }

  /// Says the share is running — and, when no relay has answered, says the
  /// link carries nothing yet.
  ///
  /// Worth telling because the link is minted on the device and handed over
  /// whether or not a relay ever answered: sent with the network down, it
  /// opens on a blank viewer, and neither the sender nor whoever receives it
  /// has any way to tell that from a share that is simply quiet.
  void _showShareStillActive(BuildContext context, LiveShareCubit sharing) {
    final l10n = AppLocalizations.of(context);
    showSingleSnackBar(
      context,
      SnackBar(
        content: Text(
          sharing.state.connectedRelays > 0
              ? l10n.liveShareStillActive
              : l10n.liveShareNotPublished,
        ),
        duration: const Duration(seconds: 10),
        persist: false,
        action: SnackBarAction(
          label: l10n.btnStop,
          onPressed: () => unawaited(sharing.stop()),
        ),
      ),
    );
  }

  /// Shared by both layouts: the control is reachable whether or not a
  /// recording is running, since a share can be armed in advance. Only one of
  /// the two branches is ever mounted, so the hero tag stays unique.
  Widget _fab(BuildContext context, AppLocalizations l10n) {
    return BlocBuilder<LiveShareCubit, LiveShareState>(
      builder: (context, share) {
        final sharing = context.read<LiveShareCubit>();
        return FloatingActionButton.extended(
          heroTag: 'live-share',
          onPressed: share.isStarting
              ? null
              : () {
                  Future<void> open() async {
                    if (context.mounted) {
                      await _showLiveShareActions(context, sharing);
                    }
                  }

                  unawaited(runOutsideMap?.call(open) ?? open());
                },
          backgroundColor: share.isActive && share.connectedRelays > 0
              ? kMint
              : AppColors.secondary.background,
          foregroundColor: share.isActive && share.connectedRelays > 0
              ? Colors.black
              : AppColors.secondary.foreground,
          icon: share.isStarting
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  share.isActive && share.connectedRelays > 0
                      ? Icons.share_location_rounded
                      : Icons.share_location_outlined,
                ),
          label: Text(
            share.isStarting
                ? l10n.liveSharePreparing
                : share.isActive
                ? share.connectedRelays > 0
                      ? l10n.liveShareConnected
                      // A share that has never reached a relay is not
                      // reconnecting, it is still trying for the first time —
                      // and saying "reconnecting" when nothing was ever
                      // connected reads as if the link had been working.
                      : share.everConnected
                      ? l10n.liveShareDisconnected
                      : l10n.liveShareConnecting
                : l10n.liveShareButton,
            overflow: TextOverflow.ellipsis,
          ),
        );
      },
    );
  }

  Future<void> _showLiveShareActions(
    BuildContext context,
    LiveShareCubit sharing, {
    bool showStartDialog = false,
  }) async {
    final l10n = AppLocalizations.of(context);
    if (showStartDialog || !sharing.state.isActive) {
      var password = '';
      var obscurePassword = true;
      final start = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            scrollable: true,
            title: Text(l10n.liveShareTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(l10n.liveSharePasswordHelp),
                const SizedBox(height: 16),
                TextField(
                  onChanged: (value) => password = value,
                  obscureText: obscurePassword,
                  autocorrect: false,
                  enableSuggestions: false,
                  autofillHints: null,
                  decoration: InputDecoration(
                    labelText: l10n.liveSharePassword,
                    prefixIcon: const Icon(Icons.lock_outline_rounded),
                    suffixIcon: IconButton(
                      tooltip: obscurePassword
                          ? l10n.showPassword
                          : l10n.hidePassword,
                      icon: Icon(
                        obscurePassword
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                      onPressed: () => setDialogState(
                        () => obscurePassword = !obscurePassword,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(l10n.btnCancel),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(l10n.shareTooltip),
              ),
            ],
          ),
        ),
      );
      if (!context.mounted ||
          start != true ||
          sharing.state.isActive ||
          sharing.state.isStarting) {
        return;
      }
      await _shareLiveLink(
        context,
        sharing,
        () => sharing.start(password: password.isEmpty ? null : password),
      );
      return;
    }
    final link = sharing.state.link;
    final action = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.liveShareTitle),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: Text(l10n.btnCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.btnStop),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.shareTooltip),
          ),
        ],
      ),
    );
    if (!context.mounted || action == null) return;
    if (action) {
      if (link == null || sharing.state.link != link) {
        await _showLiveShareActions(context, sharing, showStartDialog: true);
        return;
      }
      await _shareLiveLink(context, sharing, () async => link);
    } else {
      await sharing.stop();
    }
  }
}
