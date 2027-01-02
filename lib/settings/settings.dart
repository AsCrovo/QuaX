import 'package:material_ui/material_ui.dart';
import 'package:quax/client/accounts.dart';
import 'package:quax/generated/l10n.dart';
import 'package:quax/settings/_about.dart';
import 'package:quax/settings/_accessibility.dart';
import 'package:quax/settings/_account.dart';
import 'package:quax/settings/_data.dart';
import 'package:quax/settings/_general.dart';
import 'package:quax/settings/_home.dart';
import 'package:quax/settings/_media.dart';
import 'package:quax/settings/_posts.dart';
import 'package:quax/settings/_settings_block.dart';
import 'package:quax/settings/_theme.dart';
import 'package:quax/settings/sync_settings_screen.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/tweet/date_filter_widgets.dart';
import 'package:quax/ui/app_theme.dart';
import 'package:package_info_plus/package_info_plus.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  PackageInfo _packageInfo = PackageInfo(appName: '', packageName: '', version: '', buildNumber: '');

  @override
  void initState() {
    super.initState();

    Future.microtask(() async {
      var packageInfo = await PackageInfo.fromPlatform();

      setState(() {
        _packageInfo = packageInfo;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    var appVersion = 'v${_packageInfo.version}+${_packageInfo.buildNumber}';

    final l10n = L10n.of(context);

    final background = Theme.of(context).colorScheme.cardsPage;

    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(backgroundColor: background, title: Text(l10n.settings)),
      body: ListView(
        padding: EdgeInsets.only(top: 8, bottom: 2 + MediaQuery.paddingOf(context).bottom),
        children: [
          const SettingsBlock(children: [_AccountsRow(), _SyncRow()]),
          SettingsBlock(
            children: [
              SettingsRow(
                icon: Icons.tune,
                title: l10n.general,
                detail: l10n.general_summary,
                onTap: () => _open(context, const SettingsGeneralFragment()),
              ),
              SettingsRow(
                icon: Icons.home_outlined,
                title: l10n.home,
                detail: l10n.home_summary,
                onTap: () => _open(context, const SettingsHomeFragment()),
              ),
              SettingsRow(
                icon: Icons.notes,
                title: l10n.tweets,
                detail: l10n.tweets_summary,
                onTap: () => _open(context, const SettingsPostsFragment()),
              ),
              SettingsRow(
                icon: Icons.image_outlined,
                title: l10n.media,
                detail: l10n.media_summary,
                onTap: () => _open(context, const SettingsMediaFragment()),
              ),
              SettingsRow(
                icon: Icons.contrast,
                title: l10n.theme,
                detail: l10n.theme_summary,
                onTap: () => _open(context, const SettingsThemeFragment()),
              ),
              SettingsRow(
                icon: Icons.accessibility_new,
                title: l10n.accessibility,
                detail: l10n.accessibility_summary,
                onTap: () => _open(context, const SettingsAccessibilityFragment()),
              ),
            ],
          ),
          const SettingsDataFragment(),
          SettingsAboutFragment(appVersion: appVersion),
        ],
      ),
    );
  }

  void _open(BuildContext context, Widget page) =>
      Navigator.push(context, MaterialPageRoute(builder: (context) => page));
}

/// Opens the accounts, and says how many there are.
class _AccountsRow extends StatelessWidget {
  const _AccountsRow();

  @override
  Widget build(BuildContext context) => StreamBuilder(
    stream: accountsChanged,
    builder: (context, _) => SettingsRow(
      icon: Icons.person_outline,
      title: L10n.of(context).account,
      detail: L10n.of(context).accounts_count(knownAccounts.length),
      onTap: () => openAccountSettings(context),
    ),
  );
}

/// Opens Collector & Sync settings and shows the active role.
class _SyncRow extends StatelessWidget {
  const _SyncRow();

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final sync = readOptionalProvider<SyncController?>(context);
    final role = sync?.role ?? SyncRole.standalone;
    final detail = switch (role) {
      SyncRole.standalone => l10n.sync_role_standalone,
      SyncRole.server => l10n.sync_role_server,
      SyncRole.client => l10n.sync_role_client,
    };
    return SettingsRow(
      icon: Icons.sync_rounded,
      title: l10n.sync_settings_title,
      detail: detail,
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (context) => const SyncSettingsScreen())),
    );
  }
}
