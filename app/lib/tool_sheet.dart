import 'package:flutter/material.dart';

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

/// ツールシートの操作コールバック群
class ToolActions {
  const ToolActions({
    required this.onWrite,
    required this.onSign,
    required this.onPages,
    required this.onSend,
    required this.onOcr,
    required this.onConvert,
    required this.onImageToPdf,
    required this.onReadAloud,
    required this.onToggleKeepAwake,
    required this.onSecurity,
    required this.onCompress,
    required this.onToggleSpread,
    required this.onScan,
    this.keepAwake = false,
    this.spreadMode = false,
  });

  final VoidCallback onWrite;
  final VoidCallback onSign;
  final VoidCallback onPages;
  final VoidCallback onSend;
  final VoidCallback onOcr;
  final VoidCallback onConvert;
  final VoidCallback onImageToPdf;
  final VoidCallback onReadAloud;
  final VoidCallback onToggleKeepAwake;
  final VoidCallback onSecurity;
  final VoidCallback onCompress;
  final VoidCallback onToggleSpread;
  final VoidCallback onScan;
  final bool keepAwake;
  final bool spreadMode;
}

/// ツールシート：1段目＝頻出4種（書く／署名／ページ／送る）、2段目＝その他の道具
class ToolSheet extends StatelessWidget {
  const ToolSheet({super.key, required this.actions});

  final ToolActions actions;

  @override
  Widget build(BuildContext context) {
    Widget tile(IconData icon, String label, VoidCallback onTap,
        {bool active = false}) {
      return InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
          decoration: BoxDecoration(
            color: active
                ? Theme.of(context).colorScheme.primaryContainer
                : Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 26),
              const SizedBox(height: 6),
              Text(label,
                  style: const TextStyle(fontSize: 13),
                  textAlign: TextAlign.center),
            ],
          ),
        ),
      );
    }

    // 2段目の端数行用：幅いっぱいの横長タイル（UX-10：1つだけ浮いて見えない形）
    Widget wideTile(IconData icon, String label, VoidCallback onTap,
        {bool active = false}) {
      return InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          decoration: BoxDecoration(
            color: active
                ? Theme.of(context).colorScheme.primaryContainer
                : Theme.of(context).colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 22),
              const SizedBox(width: 8),
              Text(label, style: const TextStyle(fontSize: 13)),
              if (active) ...[
                const SizedBox(width: 8),
                const Text('ON',
                    style:
                        TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
              ],
            ],
          ),
        ),
      );
    }

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('道具',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                    child: tile(Icons.edit, '書く', actions.onWrite)),
                const SizedBox(width: 8),
                Expanded(
                    child:
                        tile(Icons.draw, '署名', actions.onSign)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.auto_stories, 'ページ', actions.onPages)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(Icons.send, '送る', actions.onSend)),
              ],
            ),
            const SizedBox(height: 16),
            const Text('その他の道具',
                style: TextStyle(fontSize: 13, color: Colors.grey)),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                    child: tile(Icons.document_scanner, '文字化',
                        actions.onOcr)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.swap_horiz, '変換', actions.onConvert)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(Icons.image, '画像→PDF',
                        actions.onImageToPdf)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.record_voice_over, '読み上げ', actions.onReadAloud)),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                    child: tile(Icons.menu_book, '見開き', actions.onToggleSpread,
                        active: actions.spreadMode)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.lock, 'パスワード', actions.onSecurity)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.compress, '圧縮', actions.onCompress)),
                const SizedBox(width: 8),
                Expanded(
                    child: tile(
                        Icons.document_scanner, 'スキャン', actions.onScan)),
              ],
            ),
            const SizedBox(height: 8),
            wideTile(Icons.lightbulb, '画面常時ON', actions.onToggleKeepAwake,
                active: actions.keepAwake),
          ],
        ),
      ),
    );
  }
}

/// 読む画面の下バー（スライダー＋表示切替＋道具）
/// 表示モードは 0=ページめくり 1=縦ページ送り 2=連続スクロール を順に切り替える。
class ReaderBottomBar extends StatelessWidget {
  const ReaderBottomBar({
    super.key,
    required this.page,
    required this.pageCount,
    required this.onJump,
    required this.onCycleViewMode,
    required this.onToggleDark,
    required this.onOpenTools,
    this.viewMode = 0,
    this.dark = false,
  });

  final int page; // 0-based
  final int pageCount;
  final ValueChanged<int> onJump;
  final VoidCallback onCycleViewMode;
  final VoidCallback onToggleDark;
  final VoidCallback onOpenTools;
  final int viewMode;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    return Material(
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              Text('${page + 1} / $pageCount',
                  style: const TextStyle(fontSize: 13)),
              Expanded(
                child: Slider(
                  value: pageCount == 0
                      ? 0
                      : page.toDouble().clamp(0, (pageCount - 1).toDouble()),
                  min: 0,
                  max: pageCount <= 1 ? 1.0 : (pageCount - 1).toDouble(),
                  onChanged: pageCount <= 1
                      ? null
                      : (v) => onJump(v.round()),
                ),
              ),
              IconButton(
                icon: Icon(switch (viewMode) {
                  0 => Icons.view_agenda,
                  1 => Icons.view_stream,
                  _ => Icons.menu_book,
                }),
                tooltip: switch (viewMode) {
                  0 => '縦ページ送りにする',
                  1 => '連続スクロールにする',
                  _ => 'ページめくりにする',
                },
                onPressed: onCycleViewMode,
              ),
              IconButton(
                icon: Icon(dark ? Icons.light_mode : Icons.dark_mode),
                tooltip: 'ダーク表示',
                onPressed: onToggleDark,
              ),
              FilledButton.icon(
                onPressed: onOpenTools,
                icon: const Icon(Icons.build, size: 18),
                label: const Text('道具'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
