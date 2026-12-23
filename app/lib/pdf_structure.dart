// Syncfusion の公開APIには「読み込んだ文書のページを並べ替える」「無圧縮の
// ストリームを圧縮する」手段が無い。別文書へ複写し直すと、フォーム・目次・
// リンク・パスワードが失われるため、内部のページツリーを直接組み替える。
// 内部APIに触れるのはこのファイルだけにし、pubspec では版を固定している。
// ignore_for_file: implementation_imports
import 'package:syncfusion_flutter_pdf/pdf.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/io/pdf_cross_table.dart'
    show PdfCrossTable;
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/pdf_document/pdf_document.dart'
    show PdfDocumentHelper;
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_array.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_dictionary.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_name.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_number.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_reference_holder.dart';
import 'package:syncfusion_flutter_pdf/src/pdf/implementation/primitives/pdf_stream.dart';

/// 親から子へ引き継がれるページ属性（PDF仕様）
const _inheritable = ['Resources', 'MediaBox', 'CropBox', 'Rotate'];

/// ページツリーを1段に平らにし、[order]（新しい並び → 元の番号）の順に並べる。
/// ページの中身・注釈・フォーム・目次の行き先・暗号化には触れない。
/// 呼んだ後は `doc.pages` を使わずに保存すること。
void arrangePageTree(PdfDocument doc, List<int> order) {
  final catalog = PdfDocumentHelper.getHelper(doc).catalog;
  final root = PdfCrossTable.dereference(catalog['Pages'])! as PdfDictionary;
  final leaves = <PdfReferenceHolder>[];
  final visited = <PdfDictionary>{};

  void walk(PdfDictionary node, Map<String, dynamic> inherited) {
    if (!visited.add(node)) return; // 壊れた文書の循環で止まらないように
    final attrs = {...inherited};
    for (final k in _inheritable) {
      if (node.containsKey(k)) attrs[k] = node[k];
    }
    final kids = PdfCrossTable.dereference(node['Kids']);
    if (kids is! PdfArray) return;
    for (var i = 0; i < kids.count; i++) {
      final ref = kids[i];
      if (ref is! PdfReferenceHolder) continue;
      final child = ref.object;
      if (child is! PdfDictionary) continue;
      if (child.containsKey('Kids')) {
        walk(child, attrs);
      } else {
        for (final e in attrs.entries) {
          if (!child.containsKey(e.key)) child[e.key] = e.value;
        }
        child['Parent'] = PdfReferenceHolder(root);
        leaves.add(ref);
      }
    }
  }

  walk(root, const {});
  if (order.any((i) => i < 0 || i >= leaves.length)) {
    throw RangeError('ページ番号が範囲外です');
  }
  final kids = PdfArray();
  for (final i in order) {
    kids.add(leaves[i]);
  }
  root['Kids'] = kids;
  root['Count'] = PdfNumber(order.length);
}

/// 圧縮されていないストリームに、保存時に圧縮する印を付ける。
/// 印を付けた数を返す。
int markUncompressedStreams(PdfDocument doc) {
  final stack = <Object?>[PdfDocumentHelper.getHelper(doc).catalog];
  final visited = <Object>{};
  var marked = 0;
  while (stack.isNotEmpty) {
    var node = stack.removeLast();
    if (node is PdfReferenceHolder) node = node.object;
    if (node == null || !visited.add(node)) continue;
    if (node is PdfArray) {
      for (var i = 0; i < node.count; i++) {
        stack.add(node[i]);
      }
    } else if (node is PdfDictionary) {
      for (final key in node.items!.keys.toList()) {
        stack.add(node[key]);
      }
      if (node is PdfStream && !node.containsKey('Filter')) {
        final type = PdfCrossTable.dereference(node['Type']);
        final isMetadata = type is PdfName && type.name == 'Metadata';
        if (!isMetadata && (node.dataStream?.length ?? 0) > 64) {
          node.compress = true;
          marked++;
        }
      }
    }
  }
  return marked;
}
