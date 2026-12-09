import 'package:flutter/material.dart';

import 'core.dart';

/// アプリの表示バージョン（pubspec.yaml の version と揃える）
const String appVersionLabel = '1.6.0';

/// プライバシーポリシーの全文（C-3）。
/// 正本は docs/PRIVACY_POLICY.md と同じ文面を保つこと。
const String privacyPolicyText = '''
プライバシーポリシー（PDFのこたえ）

「PDFのこたえ」（以下「本アプリ」）は、利用者のプライバシーを尊重し、個人情報を収集しません。

1. 収集する情報
本アプリは、氏名・メールアドレス・位置情報などの個人情報を収集しません。アカウント登録もありません。

2. PDFファイルや文字データの扱い
本アプリが開いたPDFファイル、付けた印（注釈）、文字化（OCR）の結果は、すべて利用者の端末の中だけに保存されます。開発者のサーバーを含む外部へ送信されることはありません。文字化（OCR）も端末の中で処理します。

3. 通信
本アプリは、広告・アクセス解析・クラッシュレポートのための通信を行いません。

4. 共有機能について
利用者が「送る」を選んだ時だけ、選んだファイルが端末の共有機能を通じて、利用者が選んだ相手・アプリへ渡ります。これは利用者の操作によるもので、本アプリが自動で送信することはありません。

5. データの削除
本アプリをアンインストールすると、アプリ内に保存されたPDFファイル・印・設定はすべて削除されます。本棚で文書を「消す」操作でも、その文書のデータは端末から削除されます。

6. お問い合わせ
本ポリシーに関するお問い合わせは、ストアの掲載ページに記載の連絡先までお願いします。

7. 改定
本ポリシーを改定した場合は、本アプリの更新内容またはストアの掲載ページでお知らせします。

制定日：2026年12月2日
''';

/// 設定・情報画面（C-4）：バージョン、データの置き場所、
/// プライバシー、使い方、ライセンスの置き場。
class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key, required this.store});

  final LibraryStore store;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('このアプリについて')),
      body: ListView(
        children: [
          const ListTile(
            leading: Icon(Icons.picture_as_pdf, color: Color(0xFFC2185B)),
            title: Text('PDFのこたえ',
                style: TextStyle(fontWeight: FontWeight.bold)),
            subtitle: Text('バージョン $appVersionLabel'),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.folder_open),
            title: const Text('データの置き場所'),
            subtitle: Text(
                '開いたPDFは、この端末のアプリ専用の場所にコピーして保存します。\n'
                '場所：${store.baseDir.path}\n'
                '元のファイルは変わりません。編集や印はアプリ内のコピーに保存され、'
                '「送る」「ファイルとして保存」で外に出せます。'),
          ),
          ListTile(
            leading: const Icon(Icons.privacy_tip_outlined),
            title: const Text('プライバシー'),
            subtitle: const Text(
                '個人情報は集めません。PDFも文字化（OCR）の結果も、端末の外へ送りません。'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const PrivacyPolicyScreen()),
            ),
          ),
          const ListTile(
            leading: Icon(Icons.help_outline),
            title: Text('使い方'),
            subtitle: Text('・本棚の文書をタップすると、続きから読めます\n'
                '・読む画面をタップすると道具が出ます（書く／署名／ページ／送る）\n'
                '・文書を長押しすると、名前変更・フォルダ・保存・削除ができます\n'
                '・他のアプリからPDFを共有すると、本棚に追加されます'),
          ),
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: const Text('ライセンス'),
            subtitle: const Text('使っている部品（オープンソース）の表示'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => showLicensePage(
              context: context,
              applicationName: 'PDFのこたえ',
              applicationVersion: appVersionLabel,
            ),
          ),
        ],
      ),
    );
  }
}

/// プライバシーポリシー全文の画面（C-3）
class PrivacyPolicyScreen extends StatelessWidget {
  const PrivacyPolicyScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('プライバシーポリシー')),
      body: const SingleChildScrollView(
        padding: EdgeInsets.all(16),
        child: SelectableText(privacyPolicyText,
            style: TextStyle(fontSize: 14, height: 1.7)),
      ),
    );
  }
}
