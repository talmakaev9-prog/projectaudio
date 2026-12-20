/// Add or edit one of "My stations": any https stream URL (direct stream,
/// HLS `.m3u8`, or a `.pls` / `.m3u` playlist that points at one).
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../../../data/audio/playback_source.dart';
import '../../../data/db/app_database.dart';
import '../../../main.dart' show audioHandlerProvider;
import '../application/radio_providers.dart';

class CustomStationScreen extends ConsumerStatefulWidget {
  const CustomStationScreen({super.key, this.station});

  /// null = add a new station.
  final Station? station;

  @override
  ConsumerState<CustomStationScreen> createState() =>
      _CustomStationScreenState();
}

class _CustomStationScreenState extends ConsumerState<CustomStationScreen> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.station?.name);
  late final _url = TextEditingController(
    text: widget.station?.streamUrl ?? widget.station?.resolvedUrl,
  );
  late final _logo = TextEditingController(text: widget.station?.favicon);
  late final _genre = TextEditingController(text: widget.station?.tags);
  late final _homepage = TextEditingController(text: widget.station?.homepage);
  bool _busy = false;
  String? _urlError;

  @override
  void dispose() {
    for (final c in [_name, _url, _logo, _genre, _homepage]) {
      c.dispose();
    }
    super.dispose();
  }

  String? _optional(TextEditingController c) {
    final t = c.text.trim();
    return t.isEmpty ? null : t;
  }

  Future<String?> _resolve() async {
    setState(() {
      _busy = true;
      _urlError = null;
    });
    try {
      return await resolveStreamUrl(_url.text);
    } on StreamUrlException catch (e) {
      setState(() => _urlError = e.message);
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _test() async {
    final url = await _resolve();
    if (url == null || !mounted) return;
    final name = _name.text.trim().isEmpty ? 'Test stream' : _name.text.trim();
    await ref.read(audioHandlerProvider).setQueue([
      PlaybackSource(
        kind: PlaybackKind.station,
        key: 'test:$url',
        uri: url,
        title: name,
        artworkUri: _optional(_logo),
        isLive: true,
        extras: {'source': sourceCustom, 'stationName': name},
      ),
    ]);
    if (mounted) showSnack(context, 'Playing — listen for a few seconds');
  }

  Future<void> _save() async {
    if (!(_form.currentState?.validate() ?? false)) return;
    final url = await _resolve();
    if (url == null || !mounted) return;
    await ref
        .read(radioActionsProvider)
        .saveCustom(
          existing: widget.station,
          name: _name.text.trim(),
          streamUrl: url,
          logoUrl: _optional(_logo),
          genre: _optional(_genre),
          homepage: _optional(_homepage),
        );
    if (!mounted) return;
    Navigator.pop(context);
    showSnack(context, widget.station == null ? 'Station added' : 'Saved');
  }

  Future<void> _delete() async {
    final s = widget.station;
    if (s == null) return;
    final ok = await confirmDialog(
      context,
      title: 'Delete "${s.name}"?',
      confirmLabel: 'Delete',
      destructive: true,
    );
    if (!ok) return;
    await ref.read(radioActionsProvider).deleteCustom(s);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.station != null;
    return Scaffold(
      appBar: AppBar(
        title: Text(editing ? 'Edit station' : 'Add a station'),
        actions: [
          if (editing)
            IconButton(
              tooltip: 'Delete',
              icon: const Icon(Icons.delete_outline),
              onPressed: _delete,
            ),
        ],
      ),
      body: Form(
        key: _form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextFormField(
              controller: _name,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(
                labelText: 'Name *',
                border: OutlineInputBorder(),
              ),
              validator: (v) =>
                  (v == null || v.trim().isEmpty) ? 'Give it a name' : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _url,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: 'Stream URL *',
                hintText: 'https://stream.example.com/live.mp3',
                helperText: 'Direct stream, .m3u8, .pls or .m3u (https only)',
                errorText: _urlError,
                errorMaxLines: 3,
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: 'Paste',
                  icon: const Icon(Icons.content_paste),
                  onPressed: () async {
                    final data = await Clipboard.getData(Clipboard.kTextPlain);
                    final text = data?.text?.trim();
                    if (text != null && text.isNotEmpty) _url.text = text;
                  },
                ),
              ),
              validator: (v) => (v == null || v.trim().isEmpty)
                  ? 'Enter the stream address'
                  : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _logo,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Logo image URL (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _genre,
              decoration: const InputDecoration(
                labelText: 'Genre / notes (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _homepage,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Website (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _busy ? null : _test,
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Test'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _busy ? null : _save,
                    icon: _busy
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save),
                    label: const Text('Save'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
