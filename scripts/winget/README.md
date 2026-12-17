# winget（パッケージ管理関連）

winget（Windows Package Manager）の操作を簡素化するスクリプトです。

## スクリプト一覧

### [winget-upgrade-parallel.ps1](./winget-upgrade-parallel.ps1)

`winget upgrade --all --include-unknown` を並列実行するスクリプト。
`--all` は1件ずつ順番に処理するため時間がかかりますが、このスクリプトはパッケージごとに `winget upgrade --id <Id> --exact` を同時実行します。

- `winget upgrade --include-unknown` の一覧を解析し、`ForEach-Object -Parallel` で同時アップグレード（既定4並列）
- 各パッケージの出力は個別のログファイルへ保存し、画面には開始／完了と最後に結果一覧を表示
- Windows Installer（MSI）同士の衝突（終了コード1618）は待機して自動で再試行
- winget自身（`Microsoft.AppInstaller`）とPowerShell（`Microsoft.PowerShell`）は、並列処理の後に1件ずつ実行

```powershell
# アップグレード可能なすべてのパッケージを4並列で更新
.\winget-upgrade-parallel.ps1

# 6並列、特定パッケージを除外
.\winget-upgrade-parallel.ps1 -ThrottleLimit 6 -ExcludeId Mozilla.Firefox

# 対象一覧の確認のみ
.\winget-upgrade-parallel.ps1 -ListOnly

# バージョン不明のパッケージを対象外にする（--include-unknown なし相当）
.\winget-upgrade-parallel.ps1 -SkipUnknown
```

## 前提条件

1. PowerShell 7 (pwsh) が必要です（`ForEach-Object -Parallel` を使用）。
   エクスプローラーの右クリック「PowerShellで実行」はWindows PowerShell 5.1で起動しますが、その場合はpwshの新しいウィンドウ（管理者）で自動的に再起動します。
2. 管理者として実行することを推奨します。非管理者の場合、インストーラーごとのUAC確認が並列で複数表示されることがあります。
3. エクスプローラーから起動した場合は、結果を確認できるよう終了前にEnterキー待ちになります。ターミナルから実行するときも待たせたい場合は `-PauseOnExit` を付けてください。

## 補足

- MSI形式のインストーラーはWindowsの仕様で同時に1つしか実行できません。MSIのパッケージが多い場合、ダウンロードは並列化されますがインストール部分は実質的に順番待ちになります。
- 並列数を上げすぎると回線やディスクの帯域を奪い合い、かえって遅くなることがあります。4〜6程度が目安です。
- ログの既定の保存先は `%TEMP%\winget-upgrade-parallel\<日時>` です。パッケージごとに次のファイルを保存します。
  - `<Id>.log`：wingetの画面出力（診断ログから抜き出した失敗理由も追記）
  - `<Id>.winget-N.log`：wingetの詳細な診断ログ（Nは試行回数）
  - `<Id>.installer-N.log`：インストーラー自身のログ（対応しているインストーラーのみ）
- 失敗したパッケージは、結果一覧のあとにwingetが示した原因とログのパスを表示します。
  例えば「適用可能なアップグレードは見つかりませんでした」は、インストール済みのものと新しいインストーラーでインストール範囲（ユーザー単位／PC全体）が異なる場合などに起こります。
- 詳細はファイル先頭のコメント（comment-based help）を参照してください。
