# delWork

![Windows](https://img.shields.io/badge/OS-Windows%2010%20%2F%2011-0078D6?logo=windows&logoColor=white)
![PowerShell](https://img.shields.io/badge/CLI-PowerShell%205.1%2B-5391FE)
![Rust](https://img.shields.io/badge/Tray-Rust%20Win32-DEA584?logo=rust&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-green)

AI エージェントが「大きめの不要物」「旧構成・残骸」「承認レビューで削除拒否されたファイル」をその場で消さず、**人間承認の削除待ちキュー**へ安全に積み、あとから人間がまとめて確認・削除できる Windows 向けツール＆Agent Skill です。

- **AI は登録・一覧確認まで**（`-Add` / `-List`）に限定し、削除実行と UAC 昇格は必ず人間が行います。
- **登録時と削除直前の二重チェック**で、内容変更・ファイルロック・実行中プロセスの参照を検出して自動保留します。
- **PowerShell 対話 CLI** と **Rust 製 Win32 通知領域フライアウト** の両方から、1件ずつ残す／削除を選べます。

---

## 目次

- [安全設計のポイント](#安全設計のポイント)
- [エージェントスキルとして導入](#エージェントスキルとして導入)
- [CLI・通知領域トレイとして導入](#cli通知領域トレイとして導入)
- [使い方](#使い方)
- [キューの保存先と保護パス設定](#キューの保存先と保護パス設定)
- [更新・アンインストール](#更新アンインストール)
- [ソースからビルド・テスト](#ソースからビルドテスト)
- [ライセンス](#ライセンス)

---

## 安全設計のポイント

| 仕組み | 内容 |
| --- | --- |
| **権限の分離** | 非対話シェル・非管理者からは実削除（`-Apply`）を実行できません。UAC 確認後に選択 ID とキュー全体の SHA-256 ハッシュを再照合します。 |
| **改ざん・変更検知** | 登録時に配下ファイル・ディレクトリ・リンクのフィンガープリントを記録し、削除直前に変化があれば `held` として自動保留します。 |
| **使用中チェック** | 実行中プロセスのコマンドライン・実行パス参照と、ファイルの排他オープン確認で、使用中ファイルを巻き込みません。 |
| **危険パスの拒否** | ドライブ直下、Windows / Program Files / 状態領域、`protectedPaths` とその親、`.git` / worktree、リンク経由パス、OneDrive 同期ルート全体を拒否します。 |
| **リンク・OneDrive 対応** | 内部のジャンクション／シンボリックリンクは実体をたどらずリンクだけを外します。OneDrive クラウドプレースホルダーは内容をダウンロードせずに状態確認し、削除時は検査済み項目のみ安全に処理します。 |

---

## エージェントスキルとして導入

### `npx skills` を使う場合（Node.js 22.20+）

スキル集合リポジトリ、または本リポジトリから直接導入できます。

```sh
# スキル集合リポジトリから導入
npx skills add kamedesuyo/skills --skill delwork

# 本リポジトリから直接導入
npx skills add kamedesuyo/delwork --skill delwork
```

全プロジェクト共通で使う場合は `-g`、特定エージェント向けには `-a codex` などを付けてください。導入後はエージェントを再読み込み／再起動します。

### 手動配置する場合

本リポジトリの `skills/delwork/`（`SKILL.md`・`agents/`・`scripts/`・`LICENSE`）を、ご利用のエージェントのスキル配置先へコピーしてください。

> **自動セットアップについて**
> スキル初回利用時に `scripts/setup.ps1` が OS / CPU に合うピン留め版を GitHub Releases から取得し、同梱の `checksums.txt`（SHA-256）で検証してキャッシュへ配置します。PATH 変更や管理者権限は不要です。
> キャッシュ先は既定で `%LOCALAPPDATA%\delWork\cache`（環境変数 `DELWORK_CACHE_DIR` で変更可能）です。

---

## CLI・通知領域トレイとして導入

### リリースアーカイブから導入（推奨）

1. [Releases](https://github.com/kamedesuyo/delwork/releases/latest) から `delwork_<version>_windows_amd64.zip` をダウンロードして展開します。
2. 展開先フォルダで PowerShell を開き、インストーラーを実行します。

```powershell
# CLI + トレイアプリを導入し、ユーザー PATH を更新
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1

# Windows サインイン時に通知領域へ自動常駐＋すぐ起動したい場合
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -RegisterStartup -StartTray
```

主なインストールオプション：

| オプション | 説明 |
| --- | --- |
| `-InstallDir <dir>` | 配置先を変更（既定: `%LOCALAPPDATA%\Programs\delWork`） |
| `-NoPathUpdate` | ユーザー環境変数 `Path` を変更しない |
| `-RegisterStartup` | スタートアップへ `delWork.lnk` を作成し、サインイン時にトレイを自動起動 |
| `-StartTray` | インストール直後に `delWork-tray.exe` を起動 |

新しいターミナルを開いて動作確認します。

```powershell
delWork -Version
delWork -List
```

---

## 使い方

### 1. 削除候補を登録・確認する（エージェント / CLI）

```powershell
# 削除待ちキューへ登録（絶対パス・理由・確認根拠が必須）
delWork -Add -Path "C:\path\to\old-build" -Reason "旧ビルド成果物" -Evidence "現行構成から参照なしを確認"

# 一覧を確認（昇格・削除なし）
delWork -List

# 1件の詳細（登録理由・確認根拠・登録時/現在サイズ）を確認
delWork -List -Id <12文字ID>

# 機械可読 JSON で取得
delWork -List -Json
```

### 2. 人間が確認して削除する

#### ターミナルから確認・削除（対話 CLI）

```powershell
delWork
```

- `↑` / `↓`: 候補の移動
- `Enter` / `Space`: 今回は `[残す]` / `[削除]` の切り替え
- `→`: フルパス・理由・詳細の全文確認
- `Home` → `Enter`: `[削除]` の項目だけを削除へ進む（必要に応じて UAC 確認が開きます）
- `Esc` / `Q`: 何も削除せず終了

#### 通知領域トレイ（`delWork-tray.exe`）から確認・削除

- 通知領域アイコンをクリックするとフライアウトが開き、削除可能な候補が一覧表示されます。
- チェックボックスまたは `Space` で今回残す項目を除外、`Enter` またはダブルクリックで登録理由・確認根拠・容量を確認できます。
- 「N 件削除…」を押すと Windows の確認（UAC）を経て、選択済み項目だけを削除します。
- フォーカスを外すか `Esc` で静かに閉じます。Windows のライト／ダーク／ハイコントラスト設定に追従します。

### サブコマンド・スイッチ一覧

| コマンド | 用途 |
| --- | --- |
| `delWork` | 対話 UI を開いて削除候補を選択・削除（人間専用） |
| `delWork -Add -Path <p> -Reason <r> -Evidence <e>` | 削除候補を検査してキューへ登録 |
| `delWork -List` | 削除可能／保留／実体なしの一覧を表示 |
| `delWork -List -Id <id>` | 指定 ID の登録日時・理由・確認根拠を表示 |
| `delWork -List -Json` | 一覧を JSON 形式で出力 |
| `delWork -Init` | キューファイルを初期化（既存ファイルは維持） |
| `delWork -Version` | バージョンを表示 |
| `delWork -Help` | ヘルプを表示 |

---

## キューの保存先と保護パス設定

キューファイル（`delWork.pending.json`）は次の優先順位で解決されます。CLI・スキル・トレイアプリすべて同じ優先順位を使うため、エージェントが登録した候補がそのまま人間のトレイアプリへ反映されます。

1. `-QueuePath <path>` 引数（CLI 指定時）
2. 環境変数 `DELWORK_QUEUE_PATH`
3. 実行ファイルと同じフォルダの `delWork.pending.json`（**既存ファイルがある場合のみ**／ポータブル運用向け）
4. `%LOCALAPPDATA%\delWork\delWork.pending.json`（標準の保存先・初回自動作成）

### 保護パス（`protectedPaths`）

絶対に削除対象へ入れたくないフォルダがある場合は、`delWork.pending.json` の `protectedPaths` 配列に絶対パスを追加してください。指定パス自体だけでなく、その親フォルダの登録も自動で拒否されます。

```json
{
  "version": 1,
  "protectedPaths": [
    "C:\\Users\\you\\Documents\\Important"
  ],
  "entries": []
}
```

---

## 更新・アンインストール

### 更新

トレイアプリを終了してから、新しいリリースアーカイブを展開して `install.ps1` を再実行します。`%LOCALAPPDATA%\delWork\delWork.pending.json` の待ち行列と保護設定は引き継がれます。

### アンインストール

トレイアプリを終了したうえで、展開先またはリポジトリの `uninstall.ps1` を実行します。

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1

# 待ち行列データ（%LOCALAPPDATA%\delWork）も合わせて削除する場合
powershell -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1 -RemoveData
```

---

## ソースからビルド・テスト

### 必要環境

- Windows 10 / 11（x64）
- Windows PowerShell 5.1 以上
- Rust ツールチェーン（`cargo` / `rustc`、トレイアプリのビルド時）

### テストとパッケージング

```powershell
# PowerShell コア機能テスト
powershell -NoProfile -File .\tests\T_delWork.ps1 -ScratchParent $env:TEMP
powershell -NoProfile -File .\tests\T_delWorkSelection.ps1 -ScratchParent $env:TEMP
powershell -NoProfile -File .\tests\T_delWorkWindow.ps1 -Scenario existing

# Rust トレイアプリのテスト・リリースビルド
cargo test --locked --manifest-path .\tray\Cargo.toml
cargo build --release --locked --manifest-path .\tray\Cargo.toml

# 配布 ZIP と checksums.txt の生成（dist/ へ出力）
powershell -NoProfile -File .\tools\package.ps1

# 隔離ディレクトリでの展開・導入・CLI 動作確認
powershell -NoProfile -File .\tools\verify-release.ps1
```

---

## ライセンス

MIT License（詳細は [LICENSE](LICENSE) を参照してください）。
