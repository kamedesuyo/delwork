# delwork

Windows 上で大きめの不要物・旧構成・削除が拒否されたファイルなどを「削除待ちキュー（`delWork`）」へ安全に登録・確認するためのエージェントスキルです。

AI エージェントは `-Add` と `-List` のみに限定し、実削除と UAC 昇格は必ず人間がターミナルまたは通知領域トレイアプリから確認・実行します。

## 概要と特徴

- **AI と人間の明確な権限分離**: エージェントは不要・未使用の根拠を確認して登録するまでを担当し、削除実行や昇格には進みません。
- **登録時・削除直前の二重検証**: ファイル内容のフィンガープリント照合、排他ロック確認、プロセス参照確認、保護パス／`.git`／リンク／OneDrive ガードを本体側で自動適用します。
- **SHA-256 検証付き自動セットアップ**: 初回実行時に `kamedesuyo/delwork` のピン留めリリースから実行一式を取得・検証してキャッシュします。`PATH` の変更や管理者権限は不要です。
- **トレイアプリとのシームレス連携**: 既定のキュー（`%LOCALAPPDATA%\delWork\delWork.pending.json`）を共有するため、エージェントが登録した項目がそのまま人間の通知領域トレイ（`delWork-tray.exe`）に表示されます。

## 必要条件

- **対応 OS / CPU**: Windows 10 / 11（x64 / ARM64）、PowerShell 5.1 以上
- **ネットワーク**: 初回またはキャッシュ再取得時に [GitHub Releases](https://github.com/kamedesuyo/delwork/releases) への HTTPS アクセスが必要（Rust / Python / Node.js ランタイムは不要）

## 導入方法

### `npx skills` を使う場合（Node.js 22.20+）

```sh
npx skills add kamedesuyo/skills --skill delwork
```

単体リポジトリ（`kamedesuyo/delwork`）から導入する場合は `--skill delwork` を付けて `kamedesuyo/delwork` を指定します。

### 手動配置する場合

[kamedesuyo/skills](https://github.com/kamedesuyo/skills) の `skills/delwork/` ディレクトリ一式を、ご利用のエージェントのスキル配置先へコピーしてください。入口は [SKILL.md](SKILL.md) です。

### ディレクトリ構成

```text
skills/delwork/
├── LICENSE
├── README.md
├── SKILL.md
├── agents/
│   └── openai.yaml
└── scripts/
    ├── VERSION         # 取得する delWork リリースのピン留めバージョン
    ├── checksums.txt   # アーカイブ・各ファイルの SHA-256 チェックサム
    └── setup.ps1       # Windows 用セットアップ・検証スクリプト
```

## 使い方

### 1. CLI の準備

セッションごとに 1 回、`scripts/setup.ps1` を実行して `delWork.cmd` のパスを取得します。`<skill-directory>` は `SKILL.md` を含むディレクトリの絶対パスへ置き換えてください。

```powershell
$delWork = & '<skill-directory>/scripts/setup.ps1'
& $delWork -Version
& $delWork -List
```

※ 環境変数 `DELWORK_CACHE_DIR` でキャッシュ保存先を変更できます（既定: `%LOCALAPPDATA%\delWork\cache`）。

### 2. 削除候補の登録と一覧確認（エージェント操作）

```powershell
# 削除待ちへ登録（絶対パス・理由・確認根拠を指定）
& $delWork -Add -Path '<absolute-local-path>' -Reason '<不要な理由>' -Evidence '<確認根拠または拒否記録>'

# 一覧確認（読み取り専用）
& $delWork -List
& $delWork -List -Json
& $delWork -List -Id <12文字ID>
```

### 3. 人間による確認と削除

エージェントが登録した候補は、人間がターミナルで `delWork` を実行するか、本体インストーラーで導入した通知領域トレイアプリ（`delWork-tray.exe`）から確認して削除します。本体 CLI・トレイアプリの導入手順や保護パス設定は [kamedesuyo/delwork](https://github.com/kamedesuyo/delwork) を参照してください。

## ライセンス

MIT License（詳細は [LICENSE](LICENSE) を参照してください）。
