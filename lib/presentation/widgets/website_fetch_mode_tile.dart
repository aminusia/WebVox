import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:webvox/data/sources/remote/site_fetch_preference.dart';
import 'package:webvox/presentation/providers/providers.dart';

String _modeLabel(SiteFetchMode mode) => switch (mode) {
  SiteFetchMode.unknown => 'Auto',
  SiteFetchMode.direct => 'Grep',
  SiteFetchMode.webView => 'WebView',
};

String _modeDescription(SiteFetchMode mode) => switch (mode) {
  SiteFetchMode.unknown => 'Test direct HTTP first, then fall back to WebView',
  SiteFetchMode.direct => 'Fetch the page HTML directly (fast, no WebView)',
  SiteFetchMode.webView => 'Always render the page in the WebView',
};

/// Lists every website in the library and lets the user manually override how
/// its articles are fetched: direct HTTP ("Grep"), WebView, or Auto.
class WebsiteFetchModeTile extends ConsumerStatefulWidget {
  const WebsiteFetchModeTile({super.key});

  @override
  ConsumerState<WebsiteFetchModeTile> createState() =>
      _WebsiteFetchModeTileState();
}

class _WebsiteFetchModeTileState extends ConsumerState<WebsiteFetchModeTile> {
  List<({String host, SiteFetchMode mode})> _sites = const [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final remembered = await SiteFetchPreference.all();
    final modes = {for (final site in remembered) site.host: site.mode};

    List<String> domains = const [];
    try {
      domains = await ref.read(articleRepositoryProvider).getWebsiteDomains();
    } catch (e) {
      debugPrint('[WebsiteFetchModeTile] Could not load domains: $e');
    }

    final hosts =
        {...domains, ...modes.keys}.where((host) => host.isNotEmpty).toList()
          ..sort();

    if (!mounted) return;
    setState(() {
      _sites = [
        for (final host in hosts)
          (host: host, mode: modes[host] ?? SiteFetchMode.unknown),
      ];
      _loading = false;
    });
  }

  Future<void> _setMode(String host, SiteFetchMode mode) async {
    await SiteFetchPreference.setMode(host, mode);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;

    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            'Choose how each website is loaded. "Grep" fetches the HTML '
            'directly; "WebView" renders the page in a browser. "Auto" tests '
            'direct first and falls back to WebView.',
            style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
          ),
        ),
        if (_sites.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: Text(
              'Websites appear here after you open or cache an article.',
              style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          )
        else
          for (var i = 0; i < _sites.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                indent: 16,
                endIndent: 16,
                color: cs.outlineVariant.withAlpha(80),
              ),
            ListTile(
              title: Text(
                _sites[i].host,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                _modeDescription(_sites[i].mode),
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
              trailing: SizedBox(
                width: 124,
                child: DropdownButton<SiteFetchMode>(
                  value: _sites[i].mode,
                  isExpanded: true,
                  underline: const SizedBox.shrink(),
                  borderRadius: BorderRadius.circular(12),
                  items:
                      SiteFetchMode.values
                          .map(
                            (mode) => DropdownMenuItem(
                              value: mode,
                              child: Text(_modeLabel(mode)),
                            ),
                          )
                          .toList(),
                  onChanged: (mode) {
                    if (mode != null && mode != _sites[i].mode) {
                      _setMode(_sites[i].host, mode);
                    }
                  },
                ),
              ),
            ),
          ],
      ],
    );
  }
}
