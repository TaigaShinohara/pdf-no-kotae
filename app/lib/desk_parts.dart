import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'theme.dart';

/// 机に載った紙。文書のページとサムネイルだけに使う（角は直角）
class PaperSheet extends StatelessWidget {
  const PaperSheet({
    super.key,
    this.image,
    this.icon,
    this.small = true,
    this.selected = false,
    this.fit = BoxFit.cover,
  });

  final List<int>? image;
  final IconData? icon; // ページの絵が出せない時の印
  final bool small;
  final bool selected;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    final bytes = image;
    final sheet = Container(
      decoration: BoxDecoration(
        color: AppColors.paper,
        boxShadow: small ? smallPaperShadow : paperShadow,
      ),
      // 枠は絵の上に描く（選んでも紙の大きさが変わらない）
      foregroundDecoration: selected
          ? BoxDecoration(border: Border.all(color: AppColors.ink, width: 3))
          : null,
      child: bytes != null
          ? Image.memory(
              bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
              fit: fit,
              alignment: Alignment.topCenter,
              gaplessPlayback: true)
          : icon == null
              ? null
              : Center(
                  child: Icon(icon,
                      size: small ? 32 : 56, color: AppColors.sub)),
    );
    // 横長のページは、紙も横長にする（縦の紙に入れると左右が切れたり、
    // 実際には無い余白が付いたりする）
    final ratio = bytes == null ? null : pngAspect(bytes);
    if (ratio == null || ratio <= 1) return sheet;
    return Center(child: AspectRatio(aspectRatio: ratio, child: sheet));
  }
}

/// PNGの縦横比（幅÷高さ）。PNGでなければ null
double? pngAspect(List<int> bytes) {
  if (bytes.length < 24 || bytes[0] != 0x89 || bytes[1] != 0x50) return null;
  int at(int i) =>
      bytes[i] << 24 | bytes[i + 1] << 16 | bytes[i + 2] << 8 | bytes[i + 3];
  final height = at(20);
  return height == 0 ? null : at(16) / height;
}

/// 選んだ順の番号。選べる状態の紙の右上に置く
class SelectMark extends StatelessWidget {
  const SelectMark({super.key, this.order});

  final int? order; // null＝まだ選んでいない

  @override
  Widget build(BuildContext context) {
    final on = order != null;
    return Container(
      width: 28,
      height: 28,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: on ? AppColors.ink : AppColors.paper,
        border: Border.all(color: AppColors.ink, width: 2),
      ),
      child: on
          ? Text('$order',
              textScaler: TextScaler.noScaling,
              style: const TextStyle(
                  color: AppColors.paper,
                  fontSize: 14,
                  fontWeight: FontWeight.w700))
          : null,
    );
  }
}

/// カプセル形のボタン。[seal] は署名の時だけ
class CapsuleButton extends StatelessWidget {
  const CapsuleButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.seal = false,
    this.height = 48,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool seal;
  final double height;

  @override
  Widget build(BuildContext context) {
    // 文字を大きくしている時は絵を外し、並んだボタンの字の大きさをそろえる
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 17.5;
    return FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: seal ? AppColors.seal : AppColors.paper,
        foregroundColor: seal ? AppColors.paper : AppColors.ink,
        disabledBackgroundColor: AppColors.paper.withValues(alpha: 0.5),
        disabledForegroundColor: AppColors.sub,
        minimumSize: Size(0, height),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        shape: const StadiumBorder(),
        // 字体は画面と同じものを引き継ぐ
        textStyle: Theme.of(context)
            .textTheme
            .labelLarge
            ?.copyWith(fontSize: 16, fontWeight: FontWeight.w700),
      ),
      onPressed: onPressed,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (icon != null && !largeText) ...[
            Icon(icon, size: 22),
            const SizedBox(width: 6),
          ],
          Text(label,
              textScaler: MediaQuery.textScalerOf(context)
                  .clamp(maxScaleFactor: 1.3)),
        ]),
      ),
    );
  }
}

/// 署名した後の一手。返すまで道具バーの上に出し続け、
/// 共有できたら、用事が終わったことを同じ場所で示す
class ReturnBar extends StatelessWidget {
  const ReturnBar({
    super.key,
    required this.done,
    required this.onReturn,
    required this.onClose,
    this.onUndo,
  });

  final bool done;
  final VoidCallback onReturn;
  final VoidCallback onClose;
  final VoidCallback? onUndo; // 直前の署名を取り消せる時だけ

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Row(children: [
          if (done) ...[
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: const DeskLabel('共有しました'),
              ),
            ),
            const SizedBox(width: 8),
          ] else if (onUndo != null) ...[
            CapsuleButton(label: '元に戻す', height: 56, onPressed: onUndo),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 56)),
              onPressed: done ? onClose : onReturn,
              child: Text(done ? '本棚に戻る' : '相手に返す'),
            ),
          ),
        ]),
      ),
    );
  }
}

/// 画面の下に浮く墨色の道具バー
class InkBar extends StatelessWidget {
  const InkBar({super.key, required this.child, this.radius = 36});

  final Widget child;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Material(
          color: dark ? AppColors.inkBarDark : AppColors.ink,
          borderRadius: BorderRadius.circular(radius),
          clipBehavior: Clip.antiAlias,
          child: child,
        ),
      ),
    );
  }
}

/// 道具バーの1つ分（アイコン＋文字）
class InkBarButton extends StatelessWidget {
  const InkBarButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.selected = false,
    this.seal = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool selected;
  final bool seal; // 署名の時だけ

  @override
  Widget build(BuildContext context) {
    final color = onTap == null
        ? AppColors.paper.withValues(alpha: 0.38)
        : selected
            ? AppColors.ink
            : AppColors.paper;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(24),
          child: Container(
            height: 60,
            padding: const EdgeInsets.symmetric(horizontal: 2),
            decoration: selected || seal
                ? BoxDecoration(
                    color: seal ? AppColors.seal : AppColors.paper,
                    borderRadius: BorderRadius.circular(24))
                : null,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, size: 24, color: color),
                const SizedBox(height: 4),
                Text(label, style: TextStyle(fontSize: 12, color: color)),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}

/// 紙に重なっても読める、机の色の小さな札（ページ番号・短い案内）
class DeskLabel extends StatelessWidget {
  const DeskLabel(this.text, {super.key, this.onTap, this.icon});

  final String text;
  final VoidCallback? onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return Material(
      color: theme.scaffoldBackgroundColor,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: onTap == null ? 28 : 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(
                child: Text(text,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: color)),
              ),
              if (icon != null) ...[
                const SizedBox(width: 4),
                Icon(icon, size: 18, color: color),
              ],
            ]),
          ),
        ),
      ),
    );
  }
}

/// 下線で選ぶタブ
class DeskTabs extends StatelessWidget {
  const DeskTabs({
    super.key,
    required this.labels,
    required this.index,
    required this.onChanged,
  });

  final List<String> labels;
  final int index;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: colors.outlineVariant))),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(children: [
          for (var i = 0; i < labels.length; i++)
            Semantics(
              button: true,
              selected: i == index,
              child: InkWell(
                onTap: () => onChanged(i),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 48),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      border: Border(
                          bottom: BorderSide(
                              width: 2,
                              color: i == index
                                  ? colors.onSurface
                                  : Colors.transparent)),
                    ),
                    child: Text(labels[i],
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight:
                                i == index ? FontWeight.w700 : FontWeight.w400,
                            color: i == index
                                ? colors.onSurface
                                : colors.onSurfaceVariant)),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }
}
