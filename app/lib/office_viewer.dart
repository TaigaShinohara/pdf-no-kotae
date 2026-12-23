import 'dart:io';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import 'core.dart';
import 'office.dart';
import 'pdf_ops.dart';
import 'services.dart';
import 'theme.dart';

/// Office 文書の簡易ビューア（v1.7.0、読み専用）。
///
/// 元のレイアウト・色・フォントは再現しない「簡易表示」であることを
/// 画面上部に常時示す。PDF に変換すれば署名・注釈・送信など
/// 既存の全機能につながる。
class OfficeViewerScreen extends StatefulWidget {
  const OfficeViewerScreen({
    super.key,
    required this.store,
    required this.doc,
    this.onOpenPdfDoc,
  });

  final LibraryStore store;
  final PdfDoc doc;

  /// 変換で作った PDF を開く先（未指定なら本棚へ置くだけ）
  final void Function(PdfDoc doc)? onOpenPdfDoc;

  @override
  State<OfficeViewerScreen> createState() => _OfficeViewerScreenState();
}

class _OfficeViewerScreenState extends State<OfficeViewerScreen> {
  OfficeContent? _content;
  String? _error;
  bool _searching = false;
  String _query = '';
  int _slide = 0;
  int _sheet = 0;
  bool _converting = false;

  PdfDoc get doc => widget.doc;

  @override
  void initState() {
    super.initState();
    _slide = doc.lastPage; // 前回の続き（スライド位置）
    _load();
  }

  Future<void> _load() async {
    try {
      final bytes = await File(widget.store.filePathOf(doc)).readAsBytes();
      // パースは同期処理（対象はテキスト主体で軽い。isolate 化はしない）
      final content = OfficeParser.parse(doc.kind, bytes);
      if (!mounted) return;
      setState(() {
        _content = content;
        if (content is PptxContent) {
          doc.pageCount = content.slides.length;
          if (_slide >= content.slides.length) _slide = 0;
        } else if (content is XlsxContent) {
          doc.pageCount = content.sheets.length;
        }
        doc.lastOpenedAt = DateTime.now().millisecondsSinceEpoch;
      });
      await widget.store.save();
    } catch (_) {
      if (mounted) {
        setState(() => _error = friendlyErrorMessage('ファイルを開けませんでした'));
      }
    }
  }

  Future<void> _convertToPdf() async {
    // 実行前に崩れる点を一言で予告する（既存の作法どおり）
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('PDFにしますか？'),
        content: const Text(
            'テキスト主体の簡易変換です。元のレイアウト・色・フォント・画像・図形は再現されません。'
            '作ったPDFは本棚に置かれ、署名や送信がそのまま使えます。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('PDFにする')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _converting = true);
    try {
      final bytes = await File(widget.store.filePathOf(doc)).readAsBytes();
      final pdf = await OfficeConverter.toPdf(doc.kind, bytes);
      final pdfDoc = await widget.store.registerBytes(pdf, doc.title);
      try {
        pdfDoc.pageCount = (await PdfOps.info(pdf)).pageCount;
      } catch (_) {}
      await widget.store.save();
      if (!mounted) return;
      final open = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('PDFを作りました'),
          content: Text('「${pdfDoc.title}」を本棚に置きました。開きますか？'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('あとで')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('開く')),
          ],
        ),
      );
      if (open == true && mounted) {
        Navigator.pop(context);
        widget.onOpenPdfDoc?.call(pdfDoc);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('PDFを作れませんでした'))));
      }
    } finally {
      if (mounted) setState(() => _converting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: _searching
            ? TextField(
                autofocus: true,
                decoration: const InputDecoration(
                    hintText: '文書の中で探す', border: InputBorder.none),
                onChanged: (v) => setState(() => _query = v),
              )
            : Text(doc.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: Icon(_searching ? Icons.close : Icons.search),
            tooltip: '探す',
            onPressed: () => setState(() {
              _searching = !_searching;
              if (!_searching) _query = '';
            }),
          ),
          IconButton(
            icon: const Icon(Icons.ios_share),
            tooltip: '共有する',
            onPressed: () => Share.shareXFiles(
                [XFile(widget.store.filePathOf(doc))],
                subject: doc.title),
          ),
          IconButton(
            icon: const Icon(Icons.picture_as_pdf),
            tooltip: 'PDFにする',
            onPressed: _converting ? null : _convertToPdf,
          ),
        ],
      ),
      body: Column(
        children: [
          // 簡易表示であることを最初から示す（偽らない）
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Text(
              '簡易表示です（${doc.kindLabel}）。元のレイアウト・色・フォントは再現されません。',
              style: const TextStyle(fontSize: 12, color: AppColors.sub),
            ),
          ),
          if (_converting)
            const LinearProgressIndicator()
          else
            const SizedBox(height: 4),
          // 中身は紙の上に置く
          Expanded(
            child: Material(color: AppColors.paper, child: _body()),
          ),
        ],
      ),
      bottomNavigationBar: _content is PptxContent ? _slideBar() : null,
    );
  }

  Widget _body() {
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center),
        ),
      );
    }
    final content = _content;
    if (content == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return switch (content) {
      DocxContent c => _docxView(c),
      PptxContent c => _pptxView(c),
      XlsxContent c => _xlsxView(c),
      _ => const Center(child: Text('対応していない形式です')),
    };
  }

  // ---- DOCX ----

  Widget _docxView(DocxContent content) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        for (final b in content.blocks)
          switch (b.type) {
            OfficeBlockType.paragraph => _paragraph(b),
            OfficeBlockType.table => _table(b.rows ?? const []),
            OfficeBlockType.image => Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Image.memory(b.imageBytes!, fit: BoxFit.contain),
              ),
          },
      ],
    );
  }

  Widget _paragraph(OfficeBlock b) {
    final base = switch (b.headingLevel) {
      1 => const TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
      2 => const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      3 => const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
      _ => const TextStyle(fontSize: 16, height: 1.6),
    };
    if (b.text.trim().isEmpty) return const SizedBox(height: 8);
    return Padding(
      padding: EdgeInsets.only(
          left: b.bullet ? 8 : 0, top: b.headingLevel > 0 ? 14 : 2, bottom: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (b.bullet)
            Text('・', style: base)
          ,
          Expanded(
            child: RichText(
              text: TextSpan(
                style: base.copyWith(
                    color: Theme.of(context).colorScheme.onSurface),
                children: [
                  for (final run in b.runs)
                    ..._runSpans(run, base),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 検索語をハイライトしながら run を Span にする
  List<TextSpan> _runSpans(OfficeRun run, TextStyle base) {
    final style = base.copyWith(
      fontWeight: run.bold ? FontWeight.w700 : base.fontWeight,
      fontStyle: run.italic ? FontStyle.italic : base.fontStyle,
    );
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return [TextSpan(text: run.text, style: style)];
    final spans = <TextSpan>[];
    final lower = run.text.toLowerCase();
    var i = 0;
    while (true) {
      final idx = lower.indexOf(q, i);
      if (idx < 0) {
        spans.add(TextSpan(text: run.text.substring(i), style: style));
        break;
      }
      if (idx > i) spans.add(TextSpan(text: run.text.substring(i, idx), style: style));
      spans.add(TextSpan(
        text: run.text.substring(idx, idx + q.length),
        style: style.copyWith(
          backgroundColor: Colors.yellow.shade300,
          color: Colors.black,
        ),
      ));
      i = idx + q.length;
    }
    return spans;
  }

  Widget _table(List<List<String>> rows) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final cols = rows.map((r) => r.length).fold(0, (a, b) => a > b ? a : b);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          border: TableBorder.all(color: AppColors.line),
          children: [
            for (var ri = 0; ri < rows.length; ri++)
              TableRow(
                decoration: ri == 0
                    ? BoxDecoration(color: AppColors.desk)
                    : null,
                children: [
                  for (var ci = 0; ci < cols; ci++)
                    Container(
                      constraints: const BoxConstraints(maxWidth: 220),
                      padding: const EdgeInsets.all(6),
                      child: _highlightedText(
                        ci < rows[ri].length ? rows[ri][ci] : '',
                        TextStyle(
                          fontSize: 14,
                          fontWeight:
                              ri == 0 ? FontWeight.w700 : FontWeight.normal,
                        ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  /// 検索ハイライトつきのプレーンテキスト（表・スライド・シート用）
  Widget _highlightedText(String text, TextStyle style) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty || text.isEmpty) return Text(text, style: style);
    final spans = <TextSpan>[];
    final lower = text.toLowerCase();
    var i = 0;
    while (true) {
      final idx = lower.indexOf(q, i);
      if (idx < 0) {
        spans.add(TextSpan(text: text.substring(i)));
        break;
      }
      if (idx > i) spans.add(TextSpan(text: text.substring(i, idx)));
      spans.add(TextSpan(
        text: text.substring(idx, idx + q.length),
        style: TextStyle(
            backgroundColor: Colors.yellow.shade300, color: Colors.black),
      ));
      i = idx + q.length;
    }
    return RichText(text: TextSpan(style: style, children: spans));
  }

  // ---- PPTX ----

  Widget _slideBar() {
    final content = _content as PptxContent;
    return SafeArea(
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          IconButton(
            icon: const Icon(Icons.chevron_left),
            tooltip: '前のスライド',
            onPressed: _slide > 0 ? () => _goSlide(_slide - 1) : null,
          ),
          Text('${_slide + 1} / ${content.slides.length}'),
          IconButton(
            icon: const Icon(Icons.chevron_right),
            tooltip: '次のスライド',
            onPressed: _slide < content.slides.length - 1
                ? () => _goSlide(_slide + 1)
                : null,
          ),
        ],
      ),
    );
  }

  void _goSlide(int i) {
    setState(() => _slide = i);
    doc.lastPage = i;
    widget.store.save();
  }

  Widget _pptxView(PptxContent content) {
    final slide = content.slides[_slide.clamp(0, content.slides.length - 1)];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (slide.title.isNotEmpty)
            _highlightedText(
                slide.title,
                const TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
          const SizedBox(height: 12),
          for (final line in slide.lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _highlightedText(
                  line, const TextStyle(fontSize: 16, height: 1.6)),
            ),
          for (final img in slide.images)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Image.memory(img, fit: BoxFit.contain),
            ),
        ],
      ),
    );
  }

  // ---- XLSX ----

  Widget _xlsxView(XlsxContent content) {
    final sheet = content.sheets[_sheet.clamp(0, content.sheets.length - 1)];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          child: Row(
            children: [
              for (var i = 0; i < content.sheets.length; i++)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(content.sheets[i].name),
                    selected: i == _sheet,
                    onSelected: (_) => setState(() => _sheet = i),
                  ),
                ),
            ],
          ),
        ),
        if (sheet.truncated)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Text('大きい表のため、先頭の一部だけを表示しています',
                style: TextStyle(fontSize: 12, color: AppColors.sub)),
          ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.vertical,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: _table(sheet.rows),
            ),
          ),
        ),
      ],
    );
  }
}
