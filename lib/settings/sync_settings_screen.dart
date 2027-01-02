import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_triple/flutter_triple.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/settings/_settings_block.dart';
import 'package:quax/settings/sync_backfill_screen.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/sync/sync_models.dart';
import 'package:quax/sync/sync_relay_tunnel.dart';
import 'package:quax/ui/app_theme.dart';

/// Full configuration and status dashboard for Standalone / Collector Server / Primary Client modes.
class SyncSettingsScreen extends StatefulWidget {
  const SyncSettingsScreen({super.key});

  @override
  State<SyncSettingsScreen> createState() => _SyncSettingsScreenState();
}

class _SyncSettingsScreenState extends State<SyncSettingsScreen> {
  final _serverPortCtrl = TextEditingController();
  final _serverTokenCtrl = TextEditingController();
  final _requestIntervalCtrl = TextEditingController();
  final _roundIntervalCtrl = TextEditingController();
  final _retentionDaysCtrl = TextEditingController();
  final _relayUrlCtrl = TextEditingController();

  final _clientLanUrlCtrl = TextEditingController();
  final _clientRemoteUrlCtrl = TextEditingController();
  final _clientTokenCtrl = TextEditingController();

  bool _hydrated = false;
  bool _obscureServerToken = true;
  bool _obscureClientToken = true;
  bool _relayEnabled = false;
  bool _serverAutoStart = true;
  SyncQuietSetting _quietSetting = SyncQuietSetting.slowDown;
  int _quietStartHour = SyncCollectorConfig.defaultQuietStartHour;
  int _quietEndHour = SyncCollectorConfig.defaultQuietEndHour;
  bool _clientAutoSync = true;
  bool _clientPreferProxy = false;
  bool _testingConnection = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hydrated) {
      _hydrated = true;
      final sync = context.read<SyncController>();
      _applySettingsToForm(sync.state.settings);
      if (sync.isServerMode) {
        sync.refreshServerDiagnostics();
      }
    }
  }

  void _applySettingsToForm(SyncSettingsData s) {
    _serverPortCtrl.text = '${s.serverPort}';
    _serverTokenCtrl.text = s.serverToken;
    _requestIntervalCtrl.text = '${s.requestIntervalSeconds}';
    _roundIntervalCtrl.text = '${s.roundIntervalMinutes}';
    _retentionDaysCtrl.text = '${s.retentionDays}';
    _relayUrlCtrl.text = s.relayUrl;
    _relayEnabled = s.relayEnabled;
    _serverAutoStart = s.serverAutoStart;
    _quietSetting = s.quietSetting;
    _quietStartHour = s.quietStartHour;
    _quietEndHour = s.quietEndHour;

    _clientLanUrlCtrl.text = s.clientLanUrl;
    _clientRemoteUrlCtrl.text = s.clientRemoteUrl;
    _clientTokenCtrl.text = s.clientToken;
    _clientAutoSync = s.clientAutoSync;
    _clientPreferProxy = s.clientPreferProxy;
  }

  @override
  void dispose() {
    _serverPortCtrl.dispose();
    _serverTokenCtrl.dispose();
    _requestIntervalCtrl.dispose();
    _roundIntervalCtrl.dispose();
    _retentionDaysCtrl.dispose();
    _relayUrlCtrl.dispose();
    _clientLanUrlCtrl.dispose();
    _clientRemoteUrlCtrl.dispose();
    _clientTokenCtrl.dispose();
    super.dispose();
  }

  void _snack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _saveServer(SyncController sync) async {
    final l10n = L10n.of(context);
    final port = int.tryParse(_serverPortCtrl.text.trim()) ?? 8765;
    final reqSec = int.tryParse(_requestIntervalCtrl.text.trim()) ?? 90;
    final roundMin = int.tryParse(_roundIntervalCtrl.text.trim()) ?? 20;
    final retention = int.tryParse(_retentionDaysCtrl.text.trim()) ?? 14;
    await sync.saveServerSettings(
      port: port,
      token: _serverTokenCtrl.text,
      requestIntervalSeconds: reqSec,
      roundIntervalMinutes: roundMin,
      quietStartHour: _quietStartHour,
      quietEndHour: _quietEndHour,
      quietSetting: _quietSetting,
      retentionDays: retention,
      autoStart: _serverAutoStart,
      relayEnabled: _relayEnabled,
      relayUrl: _relayUrlCtrl.text,
    );
    _applySettingsToForm(sync.state.settings);
    if (mounted) setState(() {});
    _snack(l10n.sync_settings_saved);
  }

  Future<void> _saveClient(SyncController sync) async {
    final l10n = L10n.of(context);
    await sync.saveClientSettings(
      lanUrl: _clientLanUrlCtrl.text,
      remoteUrl: _clientRemoteUrlCtrl.text,
      token: _clientTokenCtrl.text,
      autoSync: _clientAutoSync,
      preferProxy: _clientPreferProxy,
    );
    _applySettingsToForm(sync.state.settings);
    if (mounted) setState(() {});
    _snack(l10n.sync_settings_saved);
  }

  Future<void> _copyPairingConfig(SyncController sync, {required bool asBase64}) async {
    final l10n = L10n.of(context);
    await _saveServer(sync);
    final payload = await sync.buildPairingPayload();
    await Clipboard.setData(ClipboardData(text: payload.encode(base64: asBase64)));
    _snack(l10n.sync_pairing_copied);
  }

  Future<void> _pastePairingDialog(SyncController sync) async {
    final l10n = L10n.of(context);
    final ctrl = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.sync_paste_pairing),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.sync_paste_pairing_hint, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              maxLines: 4,
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) ctrl.text = data!.text!;
                },
                icon: const Icon(Icons.content_paste, size: 18),
                label: Text(l10n.sync_paste_clipboard),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: Text(l10n.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, ctrl.text), child: Text(l10n.sync_import)),
        ],
      ),
    );
    ctrl.dispose();
    if (raw == null || raw.trim().isEmpty || !mounted) return;
    try {
      await sync.importPairingPayload(raw);
      _applySettingsToForm(sync.state.settings);
      if (mounted) setState(() {});
      _snack(l10n.sync_pairing_imported);
    } on FormatException catch (error) {
      _snack(l10n.sync_pairing_invalid(error.message));
    }
  }

  Future<void> _testConnection(SyncController sync) async {
    final l10n = L10n.of(context);
    await _saveClient(sync);
    setState(() => _testingConnection = true);
    try {
      final status = await sync.testConnection();
      final routeLabel = status.route.channel == SyncChannelKind.lan
          ? l10n.sync_route_lan
          : l10n.sync_route_remote;
      _snack(l10n.sync_test_ok(routeLabel, status.route.latencyMs, status.totalRows));
    } catch (error) {
      _snack(l10n.sync_failed_with_error(error.toString()));
    } finally {
      if (mounted) setState(() => _testingConnection = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final sync = context.read<SyncController>();
    final background = Theme.of(context).colorScheme.cardsPage;

    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(backgroundColor: background, title: Text(l10n.sync_settings_title)),
      body: ScopedBuilder<SyncController, SyncControllerState>(
        store: sync,
        onState: (context, state) => ListView(
          padding: EdgeInsets.fromLTRB(0, 8, 0, 24 + MediaQuery.paddingOf(context).bottom),
          children: [
            SettingsBlock(children: [_buildRoleSelector(context, sync, state)]),
            switch (state.role) {
              SyncRole.standalone => _buildStandaloneCard(context),
              SyncRole.server => _buildServerSection(context, sync, state),
              SyncRole.client => _buildClientSection(context, sync, state),
            },
          ],
        ),
      ),
    );
  }

  Widget _buildRoleSelector(BuildContext context, SyncController sync, SyncControllerState state) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l10n.sync_role_title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            switch (state.role) {
              SyncRole.standalone => l10n.sync_role_standalone_desc,
              SyncRole.server => l10n.sync_role_server_desc,
              SyncRole.client => l10n.sync_role_client_desc,
            },
            style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          SegmentedButton<SyncRole>(
            showSelectedIcon: false,
            segments: [
              ButtonSegment(value: SyncRole.standalone, label: Text(l10n.sync_role_standalone)),
              ButtonSegment(value: SyncRole.server, label: Text(l10n.sync_role_server)),
              ButtonSegment(value: SyncRole.client, label: Text(l10n.sync_role_client)),
            ],
            selected: {state.role},
            onSelectionChanged: (selection) async {
              final next = selection.first;
              await sync.setRole(next);
              _applySettingsToForm(sync.state.settings);
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    );
  }

  Widget _buildStandaloneCard(BuildContext context) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return SettingsBlock(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Icon(Icons.verified_user_outlined, color: colors.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  l10n.sync_standalone_hint,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildServerSection(BuildContext context, SyncController sync, SyncControllerState state) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final collector = state.collectorStatus;
    final lanUrls = state.lanAddresses.map((ip) => 'http://$ip:${state.settings.serverPort}').toList();

    return Column(
      children: [
        if (collector.alertCode != null)
          _AlertBannerCard(
            title: l10n.sync_server_alert_title(collector.alertCode!),
            message: collector.alertMessage ?? collector.lastError ?? '',
            actionLabel: l10n.sync_reset_resume,
            onAction: () => sync.resetCircuitBreaker(),
          ),
        SettingsBlock(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(l10n.sync_server_dashboard, style: Theme.of(context).textTheme.titleMedium),
                      ),
                      _StatusChip(
                        label: state.serverRunning ? l10n.sync_running : l10n.sync_stopped,
                        active: state.serverRunning,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _MetricPill(label: l10n.sync_metric_today, value: '${state.collectedToday}'),
                      _MetricPill(label: l10n.sync_metric_archived, value: '${state.totalRows}'),
                      _MetricPill(label: l10n.sync_metric_chunks, value: '${state.chunkCount}'),
                      _MetricPill(
                        label: l10n.sync_metric_gaps,
                        value: '${state.gapCount}',
                        warn: state.gapCount > 0,
                      ),
                      _MetricPill(
                        label: l10n.sync_metric_tunnel,
                        value: _tunnelLabel(l10n, state),
                        warn: state.settings.relayEnabled &&
                            state.serverRunning &&
                            state.tunnelState != SyncTunnelState.connected &&
                            state.tunnelState != SyncTunnelState.connecting,
                      ),
                    ],
                  ),
                  if (state.settings.relayEnabled &&
                      state.serverRunning &&
                      state.tunnelState != SyncTunnelState.connected &&
                      state.tunnelError != null &&
                      state.tunnelError!.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      l10n.sync_tunnel_last_error(state.tunnelError!),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.error),
                    ),
                  ],
                  if (lanUrls.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      l10n.sync_lan_addresses,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(color: colors.onSurfaceVariant),
                    ),
                    const SizedBox(height: 4),
                    for (final url in lanUrls)
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () async {
                          await Clipboard.setData(ClipboardData(text: url));
                          _snack(l10n.sync_copied);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  url,
                                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                                    fontFamily: 'monospace',
                                    color: colors.primary,
                                  ),
                                ),
                              ),
                              Icon(Icons.copy_rounded, size: 16, color: colors.onSurfaceVariant),
                            ],
                          ),
                        ),
                      ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: state.serverBusy
                            ? null
                            : () async {
                                if (state.serverRunning) {
                                  await sync.stopServer();
                                } else {
                                  try {
                                    await _saveServer(sync);
                                    await sync.startServer();
                                  } catch (error) {
                                    _snack(l10n.sync_failed_with_error(error.toString()));
                                  }
                                }
                              },
                        icon: Icon(state.serverRunning ? Icons.stop_rounded : Icons.play_arrow_rounded),
                        label: Text(state.serverRunning ? l10n.sync_stop_server : l10n.sync_start_server),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: state.serverRunning ? () => sync.collectNow() : null,
                        icon: const Icon(Icons.bolt_rounded),
                        label: Text(l10n.sync_collect_now),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _copyPairingConfig(sync, asBase64: false),
                        icon: const Icon(Icons.qr_code_2_rounded),
                        label: Text(l10n.sync_copy_pairing),
                      ),
                      if (state.settings.relayEnabled &&
                          state.serverRunning &&
                          state.tunnelState != SyncTunnelState.connected)
                        OutlinedButton.icon(
                          onPressed: () => sync.reconnectTunnelNow(force: true),
                          icon: const Icon(Icons.sync_problem_rounded),
                          label: Text(l10n.sync_tunnel_reconnect_now),
                        ),
                      if (!state.ignoringBatteryOptimizations)
                        OutlinedButton.icon(
                          onPressed: () => sync.requestIgnoreBatteryOptimizations(),
                          icon: const Icon(Icons.battery_saver_rounded),
                          label: Text(l10n.sync_ignore_battery),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        SettingsBlock(
          children: [
            ListTile(
              leading: Icon(Icons.history_rounded, color: colors.primary),
              title: Text(l10n.sync_backfill_title),
              subtitle: Text(l10n.sync_backfill_entry_subtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (context) => const SyncBackfillScreen()),
              ),
            ),
          ],
        ),
        SettingsBlock(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l10n.sync_server_config_title, style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _serverPortCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: l10n.sync_server_port,
                            hintText: '8765',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _retentionDaysCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: l10n.sync_retention_days,
                            suffixText: l10n.sync_unit_days,
                            hintText: '14',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _serverTokenCtrl,
                    obscureText: _obscureServerToken,
                    decoration: InputDecoration(
                      labelText: l10n.sync_bearer_token,
                      border: const OutlineInputBorder(),
                      isDense: true,
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: l10n.sync_toggle_visibility,
                            icon: Icon(_obscureServerToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                            onPressed: () => setState(() => _obscureServerToken = !_obscureServerToken),
                          ),
                          IconButton(
                            tooltip: l10n.sync_copy,
                            icon: const Icon(Icons.copy_rounded),
                            onPressed: () async {
                              await Clipboard.setData(ClipboardData(text: _serverTokenCtrl.text.trim()));
                              _snack(l10n.sync_copied);
                            },
                          ),
                          IconButton(
                            tooltip: l10n.sync_regenerate_token,
                            icon: const Icon(Icons.refresh_rounded),
                            onPressed: () async {
                              final next = await sync.regenerateServerToken();
                              _serverTokenCtrl.text = next;
                              _snack(l10n.sync_token_regenerated);
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _requestIntervalCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: l10n.sync_request_interval_sec,
                            suffixText: l10n.sync_unit_seconds,
                            hintText: '90',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: _roundIntervalCtrl,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(
                            labelText: l10n.sync_round_interval_min,
                            suffixText: l10n.sync_unit_minutes,
                            hintText: '20',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<SyncQuietSetting>(
                    initialValue: _quietSetting,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: l10n.sync_quiet_mode,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      DropdownMenuItem(value: SyncQuietSetting.slowDown, child: Text(l10n.sync_quiet_slow)),
                      DropdownMenuItem(value: SyncQuietSetting.pause, child: Text(l10n.sync_quiet_pause)),
                      DropdownMenuItem(value: SyncQuietSetting.off, child: Text(l10n.sync_quiet_off)),
                    ],
                    onChanged: (value) {
                      if (value != null) setState(() => _quietSetting = value);
                    },
                  ),
                  if (_quietSetting != SyncQuietSetting.off) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: _quietStartHour,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: l10n.sync_quiet_start,
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                            items: [
                              for (var h = 0; h < 24; h++)
                                DropdownMenuItem(value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
                            ],
                            onChanged: (v) {
                              if (v != null) setState(() => _quietStartHour = v);
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: DropdownButtonFormField<int>(
                            initialValue: _quietEndHour,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: l10n.sync_quiet_end,
                              border: const OutlineInputBorder(),
                              isDense: true,
                            ),
                            items: [
                              for (var h = 0; h < 24; h++)
                                DropdownMenuItem(value: h, child: Text('${h.toString().padLeft(2, '0')}:00')),
                            ],
                            onChanged: (v) {
                              if (v != null) setState(() => _quietEndHour = v);
                            },
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.sync_auto_start_boot),
                    value: _serverAutoStart,
                    onChanged: (v) => setState(() => _serverAutoStart = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.sync_relay_enabled),
                    subtitle: Text(l10n.sync_relay_enabled_desc),
                    value: _relayEnabled,
                    onChanged: (v) => setState(() => _relayEnabled = v),
                  ),
                  if (_relayEnabled) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _relayUrlCtrl,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        labelText: l10n.sync_relay_url,
                        hintText: 'wss://relay.example.com/quax-sync/tunnel',
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: () => _saveServer(sync),
                    icon: const Icon(Icons.save_outlined),
                    label: Text(l10n.sync_save_apply),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildClientSection(BuildContext context, SyncController sync, SyncControllerState state) {
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final route = state.lastSyncRoute;
    final lastSync = state.lastSyncAt;
    final timeText = lastSync == null
        ? l10n.sync_never
        : '${lastSync.hour.toString().padLeft(2, '0')}:${lastSync.minute.toString().padLeft(2, '0')}:${lastSync.second.toString().padLeft(2, '0')}';

    return Column(
      children: [
        if (state.serverAlertCode != null)
          _AlertBannerCard(
            title: l10n.sync_server_alert_title(state.serverAlertCode!),
            message: state.serverAlertMessage ?? '',
          ),
        if (state.lastSyncTruncated)
          _WarningBannerCard(message: l10n.sync_warning_truncated),
        if (state.lastSyncUnmatchedChunks > 0)
          _WarningBannerCard(message: l10n.sync_warning_chunk_mismatch(state.lastSyncUnmatchedChunks)),
        if (state.lastSyncGaps > 0)
          _WarningBannerCard(message: l10n.sync_warning_gaps(state.lastSyncGaps)),
        if (state.lastSyncError != null)
          _WarningBannerCard(message: l10n.sync_failed_with_error(state.lastSyncError!)),
        SettingsBlock(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(l10n.sync_client_dashboard, style: Theme.of(context).textTheme.titleMedium),
                      ),
                      if (route != null)
                        _StatusChip(
                          label:
                              '${route.channel == SyncChannelKind.lan ? l10n.sync_route_lan : l10n.sync_route_remote} · ${route.latencyMs}ms',
                          active: true,
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _MetricPill(label: l10n.sync_last_sync, value: timeText),
                      _MetricPill(label: l10n.sync_last_added, value: '${state.lastSyncAdded}'),
                      _MetricPill(label: l10n.sync_watermark, value: '#${state.settings.clientLastSeq}'),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        onPressed: state.syncing
                            ? null
                            : () async {
                                await _saveClient(sync);
                                final result = await sync.syncNow();
                                if (result != null) {
                                  if (result.unmatchedChunkHashes.isNotEmpty && result.addedPosts == 0) {
                                    _snack(l10n.sync_warning_chunk_mismatch(result.unmatchedChunkHashes.length));
                                  } else {
                                    _snack(
                                      result.addedPosts > 0
                                          ? l10n.sync_result_added(result.addedPosts)
                                          : l10n.sync_up_to_date,
                                    );
                                  }
                                }
                              },
                        icon: state.syncing
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.sync_rounded),
                        label: Text(state.syncing ? l10n.sync_syncing : l10n.sync_now),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: _testingConnection ? null : () => _testConnection(sync),
                        icon: _testingConnection
                            ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.network_check_rounded),
                        label: Text(l10n.sync_test_connection),
                      ),
                      OutlinedButton.icon(
                        onPressed: () => _pastePairingDialog(sync),
                        icon: const Icon(Icons.content_paste_go_rounded),
                        label: Text(l10n.sync_paste_pairing),
                      ),
                      OutlinedButton.icon(
                        onPressed: state.configBusy
                            ? null
                            : () async {
                                try {
                                  await _saveClient(sync);
                                  await sync.pullConfig();
                                  _snack(l10n.sync_config_pulled);
                                } catch (error) {
                                  _snack(l10n.sync_failed_with_error(error.toString()));
                                }
                              },
                        icon: const Icon(Icons.download_rounded),
                        label: Text(l10n.sync_pull_config),
                      ),
                      OutlinedButton.icon(
                        onPressed: state.configBusy
                            ? null
                            : () async {
                                try {
                                  await _saveClient(sync);
                                  await sync.pushConfig();
                                  _snack(l10n.sync_config_pushed);
                                } catch (error) {
                                  _snack(l10n.sync_failed_with_error(error.toString()));
                                }
                              },
                        icon: const Icon(Icons.upload_rounded),
                        label: Text(l10n.sync_push_config),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
        SettingsBlock(
          children: [
            ListTile(
              leading: Icon(Icons.history_rounded, color: colors.primary),
              title: Text(l10n.sync_backfill_title),
              subtitle: Text(l10n.sync_backfill_entry_subtitle),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (context) => const SyncBackfillScreen()),
              ),
            ),
          ],
        ),
        SettingsBlock(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l10n.sync_client_config_title, style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 6),
                  Text(
                    l10n.sync_no_cookies_note,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _clientLanUrlCtrl,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      labelText: l10n.sync_lan_url,
                      hintText: 'http://192.168.1.100:8765',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _clientRemoteUrlCtrl,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      labelText: l10n.sync_remote_url,
                      hintText: 'https://relay.example.com/quax-sync',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _clientTokenCtrl,
                    obscureText: _obscureClientToken,
                    decoration: InputDecoration(
                      labelText: l10n.sync_bearer_token,
                      border: const OutlineInputBorder(),
                      isDense: true,
                      suffixIcon: IconButton(
                        tooltip: l10n.sync_toggle_visibility,
                        icon: Icon(_obscureClientToken ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                        onPressed: () => setState(() => _obscureClientToken = !_obscureClientToken),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.sync_auto_sync_launch),
                    value: _clientAutoSync,
                    onChanged: (v) => setState(() => _clientAutoSync = v),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.sync_prefer_proxy),
                    subtitle: Text(l10n.sync_prefer_proxy_desc),
                    value: _clientPreferProxy,
                    onChanged: (v) => setState(() => _clientPreferProxy = v),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () => _saveClient(sync),
                    icon: const Icon(Icons.save_outlined),
                    label: Text(l10n.sync_save_apply),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _tunnelLabel(L10n l10n, SyncControllerState state) => switch (state.tunnelState) {
    SyncTunnelState.connected => l10n.sync_tunnel_connected,
    SyncTunnelState.connecting => l10n.sync_tunnel_connecting,
    SyncTunnelState.reconnecting => l10n.sync_tunnel_reconnecting(max(1, state.tunnelAttempt)),
    SyncTunnelState.disconnected =>
      state.settings.relayEnabled && state.serverRunning ? l10n.sync_tunnel_disconnected : l10n.sync_tunnel_off,
    SyncTunnelState.stopped => l10n.sync_tunnel_off,
  };
}

class _StatusChip extends StatelessWidget {
  final String label;
  final bool active;

  const _StatusChip({required this.label, required this.active});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: active ? colors.primaryContainer : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: active ? colors.onPrimaryContainer : colors.onSurfaceVariant,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

class _MetricPill extends StatelessWidget {
  final String label;
  final String value;
  final bool warn;

  const _MetricPill({required this.label, required this.value, this.warn = false});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: warn ? colors.errorContainer : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: warn ? colors.onErrorContainer : colors.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: warn ? colors.onErrorContainer : colors.onSurface,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _AlertBannerCard extends StatelessWidget {
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _AlertBannerCard({
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Card(
        margin: EdgeInsets.zero,
        color: colors.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.warning_amber_rounded, color: colors.onErrorContainer),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(color: colors.onErrorContainer),
                    ),
                  ),
                ],
              ),
              if (message.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  message,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onErrorContainer),
                ),
              ],
              if (actionLabel != null && onAction != null) ...[
                const SizedBox(height: 8),
                FilledButton.tonal(onPressed: onAction, child: Text(actionLabel!)),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _WarningBannerCard extends StatelessWidget {
  final String message;

  const _WarningBannerCard({required this.message});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      child: Card(
        margin: EdgeInsets.zero,
        color: colors.tertiaryContainer,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(Icons.info_outline_rounded, color: colors.onTertiaryContainer, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.onTertiaryContainer),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
