# StudioLamp

[English](README.md) | **日本語**

Mac Studio の**前面ステータスランプ（電源 LED）を通知ランプとして使う**メニューバーアプリです。
Claude Code などのツールが「許可待ち」「入力待ち」「エラー」になると、ランプの光り方で知らせます。
あわせて温度・ファン回転数の表示、返答待ちタイマー、ウィジェット、外付けタッチモニターの操作変換を備えています。

> **注意（必ずお読みください）**
> - LED の制御は、Apple が公開していない SMC キー（`LSLB` / `LSOO`）に書き込むことで行っています。
>   非公式な方法のため、**自己責任で使ってください**。将来の macOS やファームウェアで動かなくなる可能性があります。
> - 書き込みには root 権限のヘルパーを入れる必要があります。ヘルパーが書けるのはこの 2 キーだけで、
>   それ以外の要求はすべて拒否します。アプリ本体は通常の権限で動きます。
> - 動作確認は **Mac Studio（Mac16,9 / M4 Max）＋ macOS 27 の 1 台だけ**です。

## できること

- **通知ランプ**：状態ごとに違う光り方（パルス・点滅・心拍など）。複数のセッションがあっても、最も急ぐもの 1 つを表示します
- **Claude Code 連携**：付属のフックを登録するだけで、許可待ち・入力待ち・完了がランプに出ます
- **返答待ちタイマー**：Claude Code が返答を終えてから一定時間（既定 50 分）返答しないと、音とランプで知らせます。
  プロンプトキャッシュが切れる前に気づくためのものです。フォルダごとに時間の変更や OFF ができます
- **ウィジェット**：返答待ちの一覧と残り時間（表示専用）
- **他のツールからの通知**：CLI（`lampctl`）、Unix ソケット、JSON ファイルの 3 通り
- **温度表示**：CPU / GPU / SoC / SSD とファン回転数（読み取りのみ。ファン制御はしません）
- **タッチモニター**：外付けタッチモニターのタッチをマウス操作に変換（動作確認した機器は下記）

## 動作環境

- 動作確認は Mac Studio（Mac16,9 / M4 Max）と macOS 27 の組み合わせだけです。他の機種・OS での動作は確認していません
- 温度センサーの対応表は、この機種の実測をもとに作っています
- ビルドには Xcode（Swift 6）が必要です。ビルド設定上の最低バージョンは macOS 14 ですが、macOS 27 以外では確認していません
- 外部ライブラリへの依存はありません

## 導入

### 1. ビルド

```sh
./build.sh
```

そのままだと **ad-hoc 署名・ウィジェットなし**になります。ウィジェットを使うときは、Apple Development 証明書
（無料の Apple ID で作れる Personal Team でも可）を指定します。

```sh
security find-identity -v -p codesigning     # 証明書の SHA-1 を確認
STUDIOLAMP_SIGNING_IDENTITY=<SHA-1> STUDIOLAMP_TEAM_ID=<Team ID> ./build.sh
```

- **ターミナル.app から実行してください**。署名のときにキーチェーンの確認が出るので「常に許可」を選びます
- ウィジェットは、Team ID 付きの署名で読み込まれることを確認しています（ad-hoc 署名では読み込まれませんでした）
- 同じ証明書で署名し続けると、作り直してもアクセシビリティなどの許可が外れません

### 2. 配置と起動

```sh
cp -R StudioLamp.app /Applications/ && open /Applications/StudioLamp.app
```

ウィジェットは `/Applications` に置いた .app のものが登録されます。ドックには出ず、メニューバーの温度表示から操作します。

### 3. LED を光らせる（任意・管理者権限が必要）

```sh
sudo ./scripts/install_helper.sh      # 削除は sudo ./scripts/uninstall_helper.sh
```

ヘルパーを入れない場合、ランプは画面上の模擬表示だけになります（アプリ自体は普通に動きます）。

ヘルパーの安全策：
- 終了時に必ず全点灯へ戻します
- 10 分間アプリから連絡がなければ、自動で全点灯へ戻します（アプリが落ちてもランプが消えたままにならない）
- 通信はローカルの Unix ソケット（`root:staff`、`0660`）だけです

### 4. Claude Code と連携する（任意）

```sh
cp scripts/claude-code-hook.py ~/.claude/studiolamp-hook.py
```

`~/.claude/settings.json` の `hooks` で、**`Notification`・`PermissionRequest`・`Stop`・`UserPromptSubmit`・`SessionEnd`**
の 5 つに、次のコマンドを追加します（既存のフックは残したまま追記してください）。

```json
{"type": "command", "command": "/usr/bin/python3 ~/.claude/studiolamp-hook.py", "timeout": 5}
```

このフックは何も出力せず、常に成功で終わります。そのため Claude Code の動作には影響しません。

### 5. タッチモニター（任意）

- **動作確認は、ELAN 製タッチパネル（USB ID `0x04F3:0x8512`）を使うモバイルモニター 1 機種だけです**。他の機器では確認していません
- 今のコードは、この USB ID の機器だけを探す設定になっています。他の機器を試す場合は `Sources/TouchBridgeCore/TouchBridgeEngine.swift` の ID を書き換えてください
- **アクセシビリティ**（マウス操作を送るため）と**入力監視**（タッチを読むため）の許可が必要です。ダッシュボードのタッチカードから設定画面を開けます
- タッチ中にカーソルを隠すため、macOS の非公開 API を 1 か所だけ使っています

## 他のツールから通知する

```sh
bin/lampctl event waiting_permission --source my-tool --session abc --ttl 600
bin/lampctl clear --session abc
```

状態は `waiting_permission`・`error`・`waiting_input`・`finished`・`idle` の 5 つです。どれも TTL（有効期限）が切れると自動で消えるので、
解除を送り忘れてもランプが光り続けることはありません。ファイルで渡す場合は、
`~/Library/Application Support/StudioLamp/events.json` を一時ファイルからの rename で書き換えてください
（書式は `Resources/events.sample.json` を参照）。光り方は `patterns.json` で変えられます（例は `Resources/patterns.sample.json`）。

## データとプライバシー

- **ネットワーク通信は一切しません**（TCP ポートも開きません）
- 設定と入力ファイルは `~/Library/Application Support/StudioLamp/` に置きます。タッチの診断ログは `~/Library/Logs/StudioLamp/` に出ます
- フックが記録するのは、セッション ID・作業フォルダのパス・時刻だけです。会話の内容は記録しません
- ウィジェットに渡すのはフォルダ名・期限・停止したかだけです（セッション ID やフルパスは渡しません）

## 既知の制限

- 返答待ちタイマーは、Claude Code のセッションがバックグラウンドの通知で再開されたときにも取り消されることがあります（次に返答が終わった時点で再開します）
- ウィジェットがアプリの停止に気づくまで、最大で約 1 時間かかります
- 12 時間以上残っている返答待ちは、放置されたものとみなして通知しません

## 参考にしたもの

コードはすべて新規に書いたもので、以下のプロジェクトのコードは含みません。

- [dkorunic/iSMC](https://github.com/dkorunic/iSMC)（GPL-3.0）：SMC の読み取り手順の理解と、実機のキー調査に使いました
- [exelban/stats](https://github.com/exelban/stats)・[zyvren/FanPilot](https://github.com/zyvren/FanPilot)（MIT）：センサー名の対応付けの考え方を参考にしました
- [RunCat Neo](https://github.com/runcat-dev/RunCatNeo)：ダッシュボードの構成、設定画面への導線、JSON ファイルで外部と連携する方式を参考にしました

## ライセンス

[MIT License](LICENSE)
