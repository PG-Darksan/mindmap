# マインドマップアプリ (Flutter / Android)

## 機能一覧

| 機能 | 操作方法 |
|------|---------|
| ノード移動 | ドラッグ |
| キャンバスのパン/ズーム | ピンチ / 2本指スワイプ |
| ノード選択 | タップ |
| ノード編集 | ダブルタップ |
| コンテキストメニュー | 長押し |
| 子ノード追加 | 長押しメニュー or FABボタン |
| メモ追加 | 長押しメニュー → メモを編集 |
| YouTube埋め込み | 長押しメニュー → YouTube動画 |
| ノードカラー変更 | 編集シート → 色丸アイコンをタップ |
| ノード削除 | 長押しメニュー → 削除 |
| マップリセット | 右上メニュー → リセット |

## セットアップ手順

### 1. Flutter環境の準備
```bash
# Flutter SDKがインストール済みであることを確認
flutter --version
```

### 2. プロジェクトのセットアップ
```bash
cd mindmap_app
flutter pub get
```

### 3. Android実機/エミュレーターで起動
```bash
flutter run
```

### 4. APKビルド (配布用)
```bash
flutter build apk --release
# 出力先: build/app/outputs/flutter-apk/app-release.apk
```

## 依存パッケージ

- `provider` - 状態管理
- `shared_preferences` - ローカル保存
- `youtube_player_flutter` - YouTube動画埋め込み
- `uuid` - ノードID生成
- `flutter_colorpicker` - カラーピッカー

## ファイル構成

```
lib/
├── main.dart                          # エントリーポイント
├── models/
│   └── mind_map_node.dart             # ノードデータモデル
├── providers/
│   └── mind_map_provider.dart         # 状態管理・ストレージ
├── screens/
│   └── mind_map_screen.dart           # メイン画面
└── widgets/
    ├── node_widget.dart               # ノードUI
    ├── node_detail_sheet.dart         # 編集ボトムシート
    └── connection_painter.dart        # ノード接続線描画
```

## YouTube URLの対応形式

- `https://www.youtube.com/watch?v=VIDEO_ID`
- `https://youtu.be/VIDEO_ID`
- `https://www.youtube.com/embed/VIDEO_ID`

## データ保存

マップデータはデバイスのローカルストレージ（SharedPreferences）にJSON形式で自動保存されます。アプリを閉じても保持されます。
# mindmap
