import 'package:flutter/material.dart';

import 'desk_parts.dart';

/// 下から出す選択肢のシート。
/// 小さい画面や横向きでも、最後の項目まで必ずスクロールで届く。
Future<T?> showActionSheet<T>(
        BuildContext context, List<Widget> Function(BuildContext c) items) =>
    showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (c) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: items(c)),
        ),
      ),
    );

/// シートの先頭に置く、何を選ぶのかの1行
class SheetTitle extends StatelessWidget {
  const SheetTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => ListTile(
      title: Text(text, style: Theme.of(context).textTheme.titleMedium));
}

/// 「その他」の道具：毎回は使わないものだけを置く。
/// よく使う4つ（書く・署名・ページ・送る）は ReaderBottomBar に出ている
class ToolSheet extends StatelessWidget {
  const ToolSheet({
    super.key,
    required this.onOcr,
    required this.onConvert,
    required this.onCompress,
    required this.onSecurity,
    required this.onScan,
    required this.onImageToPdf,
  });

  final VoidCallback onOcr;
  final VoidCallback onConvert;
  final VoidCallback onCompress;
  final VoidCallback onSecurity;
  final VoidCallback onScan;
  final VoidCallback onImageToPdf;

  @override
  Widget build(BuildContext context) {
    Widget item(IconData icon, String title, String? note, VoidCallback onTap) =>
        ListTile(
          leading: Icon(icon),
          title: Text(title),
          subtitle: note == null ? null : Text(note),
          onTap: onTap,
        );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          item(Icons.text_fields, '文字化', '画像の文字を探せるようにします', onOcr),
          item(Icons.swap_horiz, '変換', 'Word・テキスト・画像にします', onConvert),
          item(Icons.compress, '圧縮', null, onCompress),
          item(Icons.lock_outline, 'パスワード', null, onSecurity),
          const Divider(),
          item(Icons.document_scanner_outlined, 'スキャン', '紙から新しいPDFを作ります',
              onScan),
          item(Icons.image_outlined, '画像→PDF', '画像から新しいPDFを作ります',
              onImageToPdf),
        ]),
      ),
    );
  }
}

/// 読み方のシート：見え方の切り替えと、文書の中の移動
class ReadingSheet extends StatelessWidget {
  const ReadingSheet({
    super.key,
    required this.viewMode,
    required this.spread,
    required this.dark,
    required this.keepAwake,
    required this.textMode,
    required this.bookmarked,
    required this.speaking,
    required this.onViewMode,
    required this.onSpread,
    required this.onDark,
    required this.onKeepAwake,
    required this.onTextMode,
    required this.onBookmark,
    required this.onOutline,
    required this.onReadAloud,
  });

  final int viewMode; // 0=横めくり 1=縦めくり 2=連続
  final bool spread;
  final bool dark;
  final bool keepAwake;
  final bool textMode;
  final bool bookmarked;
  final bool speaking;
  final ValueChanged<int> onViewMode;
  final ValueChanged<bool> onSpread;
  final ValueChanged<bool> onDark;
  final ValueChanged<bool> onKeepAwake;
  final VoidCallback onTextMode;
  final VoidCallback onBookmark;
  final VoidCallback onOutline;
  final VoidCallback onReadAloud;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              leading: Icon(bookmarked ? Icons.bookmark : Icons.bookmark_border),
              title: Text(bookmarked ? 'しおりを外す' : 'しおりを付ける'),
              onTap: onBookmark,
            ),
            ListTile(
              leading: const Icon(Icons.list),
              title: const Text('目次としおり'),
              onTap: onOutline,
            ),
            ListTile(
              leading: Icon(textMode
                  ? Icons.description_outlined
                  : Icons.notes),
              title: Text(textMode ? '元の見た目に戻す' : '文字だけで読む'),
              onTap: onTextMode,
            ),
            ListTile(
              leading: Icon(speaking ? Icons.stop_circle_outlined : Icons.volume_up_outlined),
              title: Text(speaking ? '読み上げを止める' : '読み上げ'),
              onTap: onReadAloud,
            ),
            const Divider(),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Wrap(spacing: 8, runSpacing: 4, children: [
                for (final (i, label)
                    in const ['横めくり', '縦めくり', '連続'].indexed)
                  ChoiceChip(
                    label: Text(label),
                    selected: viewMode == i,
                    onSelected: (_) => onViewMode(i),
                  ),
              ]),
            ),
            SwitchListTile(
              title: const Text('見開き'),
              value: spread && viewMode != 2,
              // 連続表示では2ページを並べない
              onChanged: viewMode == 2 ? null : onSpread,
            ),
            SwitchListTile(
              title: const Text('暗くする'),
              value: dark,
              onChanged: onDark,
            ),
            SwitchListTile(
              title: const Text('画面を消さない'),
              value: keepAwake,
              onChanged: onKeepAwake,
            ),
          ],
        ),
      ),
    );
  }
}

/// 読む画面の下：ページ番号と、よく使う道具
class ReaderBottomBar extends StatefulWidget {
  const ReaderBottomBar({
    super.key,
    required this.page,
    required this.pageCount,
    required this.onJump,
    required this.onWrite,
    required this.onSign,
    required this.onPages,
    required this.onSend,
    required this.onMore,
    this.signed = false,
  });

  final bool signed; // 署名を済ませた文書では、署名のボタンを目立たせない
  final int page; // 0-based
  final int pageCount;
  final ValueChanged<int> onJump;
  final VoidCallback onWrite;
  final VoidCallback onSign;
  final VoidCallback onPages;
  final VoidCallback onSend;
  final VoidCallback onMore;

  @override
  State<ReaderBottomBar> createState() => _ReaderBottomBarState();
}

class _ReaderBottomBarState extends State<ReaderBottomBar> {
  bool _jumping = false; // ページ番号を触って、スライダーを出しているか

  @override
  Widget build(BuildContext context) {
    final count = widget.pageCount;
    final canJump = count > 1;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_jumping && canJump)
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Material(
                color: Theme.of(context).scaffoldBackgroundColor,
                shape: const StadiumBorder(),
                child: Slider(
                  value: widget.page.toDouble().clamp(0, count - 1),
                  max: count - 1,
                  semanticFormatterCallback: (v) => '${v.round() + 1}ページ',
                  onChanged: (v) {
                    if (v.round() != widget.page) widget.onJump(v.round());
                  },
                ),
              ),
            ),
          Semantics(
            button: canJump,
            hint: canJump ? 'ページを移る' : null,
            child: DeskLabel(
              '${widget.page + 1} / $count',
              icon: !canJump
                  ? null
                  : _jumping
                      ? Icons.expand_more
                      : Icons.expand_less,
              onTap:
                  canJump ? () => setState(() => _jumping = !_jumping) : null,
            ),
          ),
          const SizedBox(height: 8),
          InkBar(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              child: Row(children: [
                InkBarButton(
                    icon: Icons.edit_outlined,
                    label: '書く',
                    onTap: widget.onWrite),
                InkBarButton(
                    icon: Icons.draw_outlined,
                    label: '署名',
                    seal: !widget.signed,
                    onTap: widget.onSign),
                InkBarButton(
                    icon: Icons.file_copy_outlined,
                    label: 'ページ',
                    onTap: widget.onPages),
                InkBarButton(
                    icon: Icons.ios_share, label: '送る', onTap: widget.onSend),
                InkBarButton(
                    icon: Icons.tune, label: 'その他', onTap: widget.onMore),
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}
