import 'package:flutter/material.dart';


/// アプリの表示バージョン（pubspec.yaml の version と揃える）
const String appVersionLabel = '1.8.3';

/// 目指す体験の一文。正本は docs/CONCEPT_v4.md。
/// 出す場所は docs/ART_DIRECTION.md の5で決めている
const String appPromise = '届いた書類に、サインして返す。\nそれだけのことが、それだけで終わる。';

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
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('このアプリについて')),
      body: ListView(
        children: [
          const ListTile(
            title: Text('PDFのこたえ',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700)),
            subtitle: Text('バージョン $appVersionLabel'),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 4, 16, 20),
            child: Text(appPromise, style: TextStyle(fontSize: 16, height: 1.6)),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.smartphone),
            title: const Text('データの置き場所'),
            subtitle: const Text(
                '端末の中です。元のPDFは変わりません。'),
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
            subtitle: Text('・本棚の文書に触ると、続きから読めます\n'
                '・読む画面に触ると、道具が出ます\n'
                '・長押しで、名前の変更や削除ができます\n'
                '・他のアプリの「共有」からも入れられます'),
          ),
          ListTile(
            leading: const Icon(Icons.copyright),
            title: const Text('ライセンス'),
            subtitle: const Text('使っているオープンソースの一覧'),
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
            style: TextStyle(fontSize: 16, height: 1.7)),
      ),
    );
  }
}
