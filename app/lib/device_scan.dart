import 'dart:io';

import 'package:flutter/material.dart';

import 'core.dart';
import 'pdf_ops.dart';
import 'services.dart';

/// 端末内PDFの自動検出（F13）。
/// 利用者が選んだフォルダの中にあるPDFを一覧し、本棚へ取り込む画面。
/// Android の制限で全ストレージ走査はできないため、フォルダ許可が前提。
class DeviceScanScreen extends StatefulWidget {
  const DeviceScanScreen({super.key, required this.store});

  final LibraryStore store;

  @override
  State<DeviceScanScreen> createState() => _DeviceScanScreenState();
}

class _DeviceScanScreenState extends State<DeviceScanScreen> {
  bool _loading = true;
  bool _importing = false;
  String? _folderName;
  List<DevicePdf> _found = [];
  final Set<String> _checked = {};

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    final name = await DeviceScanService.folderName();
    final list =
        name == null ? <DevicePdf>[] : await DeviceScanService.listPdfs();
    list.sort((a, b) => b.modified.compareTo(a.modified));
    if (!mounted) return;
    setState(() {
      _folderName = name;
      _found = list;
      _loading = false;
    });
  }

  Future<void> _pickFolder() async {
    final ok = await DeviceScanService.pickFolder();
    if (ok) await _reload();
  }

  String _titleOf(DevicePdf d) => d.name
      .replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '')
      .replaceAll('_', ' ');

  bool _alreadyInShelf(DevicePdf d) {
    final title = _titleOf(d);
    return widget.store.docs.any((doc) => doc.title == title);
  }

  Future<void> _importChecked() async {
    setState(() => _importing = true);
    var count = 0;
    final targets = _found.where((d) => _checked.contains(d.uri)).toList();
    for (final d in targets) {
      final path = await DeviceScanService.importDocument(d.uri);
      if (path == null) continue;
      final file = File(path);
      final PdfDoc doc;
      try {
        doc = await widget.store.importFile(file, title: _titleOf(d));
      } catch (_) {
        continue; // 読めない1件のために、残りを止めない
      } finally {
        await deleteTempCopy(file);
      }
      try {
        final bytes = await File(widget.store.filePathOf(doc)).readAsBytes();
        final info = await PdfOps.info(bytes);
        doc.pageCount = info.pageCount;
      } catch (_) {
        doc.pageCount = 0; // パスワード付き等は開く時に聞く
      }
      count++;
    }
    await widget.store.save();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(count == targets.length
                ? '$count件を本棚に入れました'
                : '$count件を本棚に入れました。${targets.length - count}件は読めませんでした')));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('端末から探す')),
      bottomNavigationBar: _checked.isEmpty
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: _importing ? null : _importChecked,
                  child: Text('選んだ${_checked.length}件を本棚に入れる'),
                ),
              ),
            ),
      body: _loading || _importing
          ? const Center(child: CircularProgressIndicator())
          : _folderName == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.find_in_page,
                            size: 48, color: Colors.grey),
                        const SizedBox(height: 12),
                        const Text(
                          '端末の中にあるPDFを探します。\n'
                          'まず、探すフォルダを選んでください（例：ダウンロード）。\n'
                          '選んだフォルダの中だけを探し、外へは送りません。',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton.icon(
                          onPressed: _pickFolder,
                          icon: const Icon(Icons.folder_open),
                          label: const Text('フォルダを選ぶ'),
                        ),
                      ],
                    ),
                  ),
                )
              : Column(
                  children: [
                    ListTile(
                      leading: const Icon(Icons.folder),
                      title: Text(_folderName!),
                      subtitle: Text('${_found.length}件のPDFが見つかりました'),
                      trailing: TextButton(
                        onPressed: _pickFolder,
                        child: const Text('フォルダを変える'),
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: _found.isEmpty
                          ? const Center(
                              child: Text('このフォルダにはPDFがありませんでした'))
                          : ListView.builder(
                              itemCount: _found.length,
                              itemBuilder: (c, i) {
                                final d = _found[i];
                                final inShelf = _alreadyInShelf(d);
                                final date = d.modified > 0
                                    ? DateTime.fromMillisecondsSinceEpoch(
                                        d.modified)
                                    : null;
                                return CheckboxListTile(
                                  value: _checked.contains(d.uri),
                                  onChanged: (v) => setState(() {
                                    if (v == true) {
                                      _checked.add(d.uri);
                                    } else {
                                      _checked.remove(d.uri);
                                    }
                                  }),
                                  title: Text(d.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                  subtitle: Text([
                                    formatBytes(d.size),
                                    if (date != null)
                                      '${date.year}/${date.month}/${date.day}',
                                    if (inShelf) '本棚にあります',
                                  ].join(' ・ ')),
                                  secondary: const Icon(Icons.picture_as_pdf),
                                );
                              },
                            ),
                    ),
                  ],
                ),
    );
  }
}
