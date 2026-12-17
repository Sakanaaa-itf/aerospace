# AeroSpace Configuration

このディレクトリには、AeroSpaceのウィンドウマネージャー設定が含まれています。

## ファイル構成

```
.config/aerospace/
├── aerospace.toml.base          # 基本設定（GitHubで共有）
├── aerospace.toml.local         # 端末固有設定（Git管理外）
├── aerospace.toml.local.example # ローカル設定のサンプル
├── aerospace.toml               # 生成される最終設定ファイル
├── build-config.sh              # 設定ビルドスクリプト
├── scripts/
│   ├── move-window-to-next-monitor-or-main-workspace.sh
│   ├── focus-visible-window.sh
│   ├── focus-visible-window.m
│   ├── switch-workspace-preserve-other-monitors.sh
│   └── restore-windows-on-monitor-detach.sh
└── README.md                    # このファイル
```

## セットアップ

### 初回セットアップ

1. サンプルファイルをコピーしてローカル設定を作成：
   ```bash
   cp ~/.config/aerospace/aerospace.toml.local.example ~/.config/aerospace/aerospace.toml.local
   ```

2. `aerospace.toml.local` を編集して、この端末固有のワークスペース割り当てを設定

3. 設定をビルド：
   ```bash
   ~/.config/aerospace/build-config.sh
   ```

### 新しい端末でのセットアップ

1. このリポジトリをクローン

2. ローカル設定を作成（サンプルファイルを参考に）：
   ```bash
   cp ~/.config/aerospace/aerospace.toml.local.example ~/.config/aerospace/aerospace.toml.local
   # エディタで編集
   ```

3. 設定をビルド：
   ```bash
   ~/.config/aerospace/build-config.sh
   ```

## 使い方

### 設定の変更

#### 基本設定（全端末共通）を変更する場合

1. `aerospace.toml.base` を編集
2. 変更をコミット＆プッシュ
3. `build-config.sh` を実行して設定を再生成

#### ワークスペース割り当て（端末固有）を変更する場合

1. `aerospace.toml.local` を編集
2. `build-config.sh` を実行して設定を再生成
3. **このファイルはコミットしない**（.gitignoreで除外済み）

### 設定の再ビルド

設定を変更したら、以下のコマンドで再ビルドします：

```bash
~/.config/aerospace/build-config.sh
```

このスクリプトは：
- `aerospace.toml.base` と `aerospace.toml.local` を結合
- `aerospace.toml` を生成
- AeroSpaceが起動中の場合は自動的に再読み込み

### マウス位置に応じたフォーカス

`focus-visible-window.sh` は AeroSpace 起動時に小さなネイティブヘルパーを一時ディレクトリへビルドし、常駐させます。
macOS のウィンドウ重なり順を使うため、設定画面などの固定サイズウィンドウと全画面サイズのウィンドウが重なっていても、カーソル位置で実際に見えている最前面のウィンドウだけがフォーカスされます。
AeroSpace 標準の `focus-follows-mouse` は重なり順を考慮しないため無効化しています。

macOSのアクセシビリティAPIで確認ダイアログと判別できるウィンドウが別のウィンドウの後ろに表示された場合、ヘルパーは一度だけ前面へ出します。
ダイアログが手前にある間は、それを覆うウィンドウへのマウス追従フォーカスを止めます。
この処理にはヘルパーのアクセシビリティ権限が必要です。

VS Code から 1Password の確認画面が開くと、ヘルパーは直前のウィンドウを記憶します。
確認画面が閉じた直後に、同じワークスペースの別の VS Code ウィンドウが選ばれた場合だけ、ヘルパーが一度だけ元のウィンドウに戻します。
ユーザーが別のウィンドウをクリックした場合や AeroSpace のショートカットを使った場合、ヘルパーは復帰を取り消します。
ヘルパーは許可とキャンセルを区別しません。

ヘルパーの変更は次のコマンドで反映できます。
AeroSpace の設定再読み込みだけでは、起動済みのヘルパーは更新されません。

```bash
~/.config/aerospace/scripts/focus-visible-window.sh --restart
```

フォーカス復帰のテストはリポジトリのルートで実行できます。
テストはウィンドウの切り替えを模擬します。

```bash
test_dir="$(mktemp -d)"
xcrun clang -fobjc-arc -framework AppKit -framework ApplicationServices -framework CoreGraphics \
  tests/focus-visible-window.m -o "$test_dir/test-focus" && "$test_dir/test-focus"
```

### 非フォーカスモニタの表示を保持したworkspace切り替え

`opt+1`〜`opt+9` は、切り替え対象ではないモニタで最前面のウィンドウを記憶してからworkspaceを切り替えます。
切り替えによるアプリのアクティブ化で別モニタの同一アプリウィンドウが前面へ出ても、元のウィンドウだけをフォーカスを奪わず前面へ戻します。

### サブモニタ取り外し時の自動復帰

この設定では、サブモニタ運用用のワークスペースとして `workspace 10` を使います。

- サブモニタ接続中は `workspace 10` をそのまま利用
- サブモニタが無い状態では、`workspace 10` 上のウィンドウをアプリごとの規定ワークスペースへ自動で戻す
- 規定ワークスペースは `[[on-window-detected]]` の `move-node-to-workspace` を参照（`local` を優先し、無ければ `base` を参照）

実行トリガー:
- `after-startup-command` で監視スクリプトを起動
- `on-focused-monitor-changed` でも同スクリプトを呼び、モニタ変更後の復帰漏れを防止

手動実行（必要な場合）:
```bash
~/.config/aerospace/scripts/restore-windows-on-monitor-detach.sh
```

## ワークスペース割り当ての例

`aerospace.toml.local` の例：

```toml
# Chrome → workspace 1
[[on-window-detected]]
if.app-id = 'com.google.Chrome'
run = 'move-node-to-workspace 1'

# VS Code → workspace 2
[[on-window-detected]]
if.app-id = 'com.microsoft.VSCode'
run = 'move-node-to-workspace 2'

# Slack → workspace 5
[[on-window-detected]]
if.app-id = 'com.tinyspeck.slackmacgap'
run = 'move-node-to-workspace 5'
```

### アプリケーションIDの確認方法

```bash
# 起動中のアプリケーションのIDを確認
osascript -e 'id of app "アプリケーション名"'

# 例
osascript -e 'id of app "Google Chrome"'
# => com.google.Chrome
```

## Git管理

### コミットするファイル
- `aerospace.toml.base` - 基本設定
- `aerospace.toml.local.example` - ローカル設定のサンプル
- `build-config.sh` - ビルドスクリプト
- `README.md` - このドキュメント

### コミットしないファイル（.gitignore設定済み）
- `aerospace.toml` - 生成されるファイル
- `aerospace.toml.local` - 端末固有の設定

## トラブルシューティング

### 設定が反映されない

1. 設定をビルドし直す：
   ```bash
   ~/.config/aerospace/build-config.sh
   ```

2. AeroSpaceを再読み込み：
   ```bash
   aerospace reload-config
   ```

3. サブモニタ取り外し時の復帰確認：
   ```bash
   aerospace list-windows --workspace 10 --monitor all --format '%{window-id}|%{app-name}|%{app-bundle-id}|%{workspace}|%{monitor-id}'
   ```

### ローカル設定がない状態でビルドしても問題ない？

はい、問題ありません。`aerospace.toml.local` がない場合は、基本設定のみで設定ファイルが生成されます（警告メッセージが表示されますが、エラーではありません）。
