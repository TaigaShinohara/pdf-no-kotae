# UIカタログ：PDFのこたえ

- 最終更新：2026-12-24（v1.8.2）
- 正本はコード。方針は `docs/ART_DIRECTION.md` 1.1
- 部品を足す、変える時は、同じPRでこの表も直す

| 部品 | 役割 | 使わない場面 | 場所 |
| --- | --- | --- | --- |
| `PaperSheet` | 文書のページを机の上の紙として見せる。横長のページは紙も横長 | 文書でないもの | `app/lib/desk_parts.dart` |
| `SelectMark` | 選んだ順番を数字で見せる | 順番に意味がない選択 | 同上 |
| `CapsuleButton` | 下に固定する用事のボタン。`seal` は署名だけ。文字を大きくしている時は絵を外す | 窓の中（`FilledButton` を使う） | 同上 |
| `InkBar` / `InkBarButton` | 下に浮く道具。書く、ページ操作、進み具合も同じ | 6つ以上並べる時（シートへ回す） | 同上 |
| `DeskLabel` | 紙に重なるページ番号と短い案内 | 長い説明 | 同上 |
| `DeskTabs` | 一覧の切り替え。Excelのシートも同じ | 選択肢の設定（`ChoiceChip` を使う） | 同上 |
| `showActionSheet` | 選択肢を下から出す | 入力がある時（窓を使う） | `app/lib/tool_sheet.dart` |
| `SheetTitle` | 何を選ぶシートかを先頭の1行で示す | 項目の名前で分かる時 | 同上 |
| `ReaderBottomBar` | 読む画面の道具とページ番号 | 読む画面の外 | 同上 |
| `ToolSheet` | 毎回は使わない道具 | よく使う4つ | 同上 |
| `ReadingSheet` | 見え方と、文書の中の移動 | 文書を変える操作 | 同上 |
