import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:activities/activities.dart';
import 'package:furtive/features/activities/bloc/activities_bloc.dart';
import 'package:furtive/features/activities/bloc/activities_event.dart';
import 'package:furtive/features/activities/bloc/activities_state.dart';
import 'package:furtive/features/activities/pages/activity_detail_page.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:intl/intl.dart';
import 'package:ui_kit/ui_kit.dart';

class ActivitiesListPage extends StatefulWidget {
  const ActivitiesListPage({
    super.key,
    this.activities,
    this.pickGpx,
    this.isVisible,
  });

  final ActivityRepository? activities;
  final Future<XFile?> Function()? pickGpx;
  final bool Function()? isVisible;

  @override
  State<ActivitiesListPage> createState() => _ActivitiesListPageState();
}

class _ActivitiesListPageState extends State<ActivitiesListPage> {
  late final _activities = widget.activities ?? ActivityRepository();
  final _scrollController = ScrollController();
  // Guards against a double-tap on a list item pushing the detail page
  // twice while the first tap's DB fetch is still in flight. See L-U6 in
  // docs/REVIEW-2026-07-FULL-APP.md.
  bool _openingActivity = false;
  bool _pickingImport = false;
  bool get _visible => mounted && (widget.isVisible?.call() ?? true);

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_loadMoreNearEnd);
    context.read<ActivitiesBloc>().add(const FetchActivities());
  }

  void _loadMoreNearEnd() {
    final bloc = context.read<ActivitiesBloc>();
    if (_scrollController.position.extentAfter < 400 &&
        !bloc.state.isLoading &&
        !bloc.state.isLoadingMore &&
        bloc.state.hasMore) {
      bloc.add(const FetchMoreActivities());
    }
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_loadMoreNearEnd)
      ..dispose();
    super.dispose();
  }

  Future<void> _pickAndImportGpx() async {
    if (_pickingImport ||
        context.read<ActivitiesBloc>().state.importStatus ==
            ActivityImportStatus.inProgress) {
      return;
    }
    setState(() => _pickingImport = true);
    final messenger = ScaffoldMessenger.of(context);
    final l10n = AppLocalizations.of(context);
    var queued = false;
    // file_selector with a .gpx-only filter. iOS / Android both honour
    // the extension list via UTType / MIME inference.
    try {
      final file =
          await (widget.pickGpx?.call() ??
              openFile(
                acceptedTypeGroups: [
                  const XTypeGroup(label: 'GPX', extensions: ['gpx']),
                ],
              ));
      if (file == null || !mounted) return;
      context.read<ActivitiesBloc>().add(
        ImportActivityFromGpx(filePath: file.path),
      );
      queued = true;
      // Lightweight "import started" toast — the success/failure result
      // arrives via the bloc listener below.
      if (_visible) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(l10n.importStarted),
            duration: const Duration(seconds: 1),
          ),
        );
      }
    } catch (_) {
      if (_visible) {
        messenger.showSnackBar(
          SnackBar(content: Text(l10n.importPickerFailed)),
        );
      }
    } finally {
      if (mounted && !queued) setState(() => _pickingImport = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return BlocListener<ActivitiesBloc, ActivitiesState>(
      listenWhen: (prev, curr) =>
          prev.importStatus != curr.importStatus || prev.error != curr.error,
      listener: (context, state) {
        if (state.importStatus == ActivityImportStatus.success ||
            state.importStatus == ActivityImportStatus.failure) {
          setState(() => _pickingImport = false);
        }
        if (state.error != null) {
          if (_visible) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  state.error!.message,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: Colors.white),
                ),
                backgroundColor: Colors.red,
                duration: const Duration(seconds: 3),
              ),
            );
          }
          context.read<ActivitiesBloc>().add(const ClearActivitiesFeedback());
          return;
        }
        if (state.importStatus == ActivityImportStatus.success) {
          if (_visible) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(l10n.importSuccess),
                duration: const Duration(seconds: 2),
              ),
            );
          }
          context.read<ActivitiesBloc>().add(const ClearActivitiesFeedback());
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(l10n.navActivities),
          actions: [
            BlocBuilder<ActivitiesBloc, ActivitiesState>(
              builder: (context, state) => IconButton(
                icon: const Icon(Icons.file_upload_outlined),
                tooltip: l10n.activitiesImportTooltip,
                onPressed:
                    _pickingImport ||
                        state.importStatus == ActivityImportStatus.inProgress
                    ? null
                    : _pickAndImportGpx,
              ),
            ),
          ],
        ),
        body: Column(
          children: [
            BlocBuilder<ActivitiesBloc, ActivitiesState>(
              builder: (context, state) =>
                  state.importStatus == ActivityImportStatus.inProgress
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        children: [
                          const LinearProgressIndicator(),
                          const SizedBox(height: 8),
                          Text(l10n.importInProgress),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            Expanded(
              child: BlocBuilder<ActivitiesBloc, ActivitiesState>(
                // Only rebuild the list when something it actually renders changed.
                // Without this the whole ListView was rebuilt on every emit, including
                // ones that touched neither the activities nor the loading/error
                // state — an omission rather than a choice, since the rest of the app
                // applies buildWhen rigorously.
                buildWhen: (previous, current) =>
                    previous.activities != current.activities ||
                    previous.isLoading != current.isLoading ||
                    previous.isLoadingMore != current.isLoadingMore ||
                    previous.error != current.error,
                builder: (context, state) {
                  // Read state from the builder param, not via context.watch (which
                  // would cause a second rebuild on every emit).
                  final activities = state.activities;

                  // Loading state ONLY when there's nothing to show yet — an error
                  // with no prior successful fetch must not render as a permanent
                  // spinner (the previous condition matched both cases identically:
                  // isLoading stays false and activities stays null on a failed
                  // fetch, per _onFetchActivities' catch block). See M12 in
                  // docs/REVIEW-2026-07-FULL-APP.md.
                  if (state.isLoading && activities == null) {
                    return const Center(child: CircularProgressIndicator());
                  }

                  if (activities == null) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            state.error?.message ?? l10n.activitiesLoadError,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: AppColors.tertiary.foreground,
                            ),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton(
                            onPressed: () => context.read<ActivitiesBloc>().add(
                              const FetchActivities(),
                            ),
                            child: Text(l10n.btnRetry),
                          ),
                        ],
                      ),
                    );
                  }

                  if (activities.isEmpty) {
                    return Center(
                      child: Text(
                        AppLocalizations.of(context).activitiesEmpty,
                        style: TextStyle(
                          fontSize: Theme.of(
                            context,
                          ).textTheme.titleLarge?.fontSize,
                          color: AppColors.tertiary.foreground,
                        ),
                      ),
                    );
                  }

                  // Locale-aware "Mar 15, 2026 14:30" / "15/03/2026 14:30" etc.
                  // — ISO substring used to leak a "T" separator into the UI.
                  final localeName = Localizations.localeOf(context).toString();
                  final dateFormat = DateFormat.yMMMd(localeName).add_Hm();
                  return ListView.builder(
                    controller: _scrollController,
                    itemCount:
                        activities.length + (state.isLoadingMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index == activities.length) {
                        return const Padding(
                          padding: EdgeInsets.all(24),
                          child: Center(child: CircularProgressIndicator()),
                        );
                      }
                      final activity = activities[index];
                      final when = dateFormat.format(
                        activity.startedAt.toLocal(),
                      );
                      final named =
                          activity.name.isNotEmpty &&
                          activity.name != kDefaultActivityName;
                      // Naming an activity used to cost its date: the name
                      // replaced it in the one line the card had, and nothing
                      // else on the card said when. Two activities with the
                      // same name — a recording and the GPX it was exported
                      // and re-imported as — were then indistinguishable, and
                      // the delete dialog says "this activity" without naming
                      // it either.
                      final title = named ? activity.name : when;
                      return Card(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: ListTile(
                          contentPadding: const EdgeInsets.all(16),
                          title: Text(
                            title,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // Only when the title is the name — an
                                // unnamed activity is already titled by its
                                // date and must not print it twice.
                                if (named) ...[
                                  Text(
                                    when,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                  const SizedBox(height: 8),
                                ],
                                Wrap(
                                  spacing: 16,
                                  runSpacing: 4,
                                  children: [
                                    // Distance is the one stat emphasized in mint —
                                    // the rest stay muted so the row reads as one
                                    // headline number plus supporting detail instead
                                    // of four equally-loud pills.
                                    StatBlock.compact(
                                      icon: Icons.straighten_rounded,
                                      label: l10n.statDistance,
                                      value:
                                          '${activity.activeDistanceInKm.fmt2} km',
                                      emphasize: true,
                                    ),
                                    StatBlock.compact(
                                      icon: Icons.timer_outlined,
                                      label: l10n.statDuration,
                                      value: activity.activeDuration.toHHMMSS(),
                                    ),
                                    StatBlock.compact(
                                      icon: Icons.speed_rounded,
                                      label: l10n.statSpeed,
                                      value:
                                          '${activity.activeSpeedKmh.fmt2} km/h',
                                    ),
                                    StatBlock.compact(
                                      icon: Icons.timelapse_rounded,
                                      label: l10n.statPace,
                                      value:
                                          '${activity.activePaceMinPerKm} /km',
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          trailing: const Icon(
                            Icons.chevron_right_rounded,
                            color: kTextMuted,
                          ),
                          onTap: () => unawaited(_openActivity(activity.id)),
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // The list holds lightweight summaries (no GPS points); load the full
  // activity with its points before opening the detail page.
  Future<void> _openActivity(String id) async {
    if (_openingActivity) return;
    _openingActivity = true;
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final l10n = AppLocalizations.of(context);
    try {
      final activity = await _activities.fetchSingle(id);
      if (!_visible) return;
      unawaited(
        navigator.push(
          MaterialPageRoute(
            builder: (context) => ActivityDetailPage(activity: activity),
          ),
        ),
      );
    } catch (e) {
      if (!_visible) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(l10n.activitiesLoadError),
          backgroundColor: Colors.red,
          duration: const Duration(seconds: 3),
        ),
      );
    } finally {
      _openingActivity = false;
    }
  }
}
