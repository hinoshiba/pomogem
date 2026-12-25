# ポモジェム

集中時間を「質量」に変え、物理演算の粒として瓶へ積み上げるiPhoneアプリです。
25分・45分・60分・90分のタイマー、記録、瓶、選択式のiCloud同期は基本無料で利用できます。
それ以外の任意の1〜360分と、スクリーンタイムで記録する勉強アプリ数の無制限は、1回限りのアプリ内課金
「ポモジェムPro」で解放します。シェアカードには、プランにかかわらずポモジェムのロゴと
公式サイトを表示します。

本リポジトリのアプリUIは日本語・英語に対応します。お問い合わせ対応は現在日本語です。

PomoGemは[App Store](https://apps.apple.com/app/id6809139517)で配信中です。App Store・IAP・CloudKitの識別子を新設し、
以前の開発版のデータや購入権利は自動移行しません。公開先と未完了のrelease gateは
[App Store設定](AppStore/configuration.yml)と[リリース手順](Docs/RELEASING.md)で管理します。

![ポモジェムのホーム画面](http_dists/public/app-home-v3.webp)

## 主な機能

- 1分を10gとして積み上げる25分／45分／60分／90分の集中タイマー
- 集中・休憩タイマーを端末の向きに合わせて上下左右に表示。設定で既定の向きを自動／上／右／下／左から選び、タイマー中も回転ボタンで切替可能（[設定・レイアウト画像と対応範囲](Docs/TimerOrientation.md)）
- ホーム・集中／休憩タイマー・設定から音楽を選択。クラシックなどの候補や自作プレイリストを取り組みごとに設定し、自動再生も選択可能。ミュージックアプリで再生し、配信曲にはApple Musicの登録が必要（[仕様と実機確認](Docs/FocusMusic.md)）
- SpriteKitの瓶、質量に応じた粒、タップ位置の局所衝撃、iPhoneの傾きに連動する重力
- 勉強と仕事を分けない一つの一覧で、取り組みを追加・編集・並べ替え・削除
- Homeの選択欄で取り組みと集中時間を選び、開始ボタンのtapで集中を開始
- 取り組みの追加・編集で科目ごとの既定の集中時間を設定。Homeで取り組みを選ぶと反映し、その回だけ時間を変更することも可能
- 100点、試験合格、納品などを質量0gの「記念石」として保存
- 合計集中時間に応じて融合する、取り組みの内訳色を反映した可動結晶。タップで動かし、長押しで内訳を確認。40年規模でも小さな積み重ねを失わない俯瞰表示
- 積んだ総質量から次の一里塚や名所を示す「重さの旅」。身近な物の重さとの比較は目安として表示
- 集中・休憩の終了音と強さを選べるアラーム。「最大」を選び、iOS 26以降で許可した場合のシステムアラームにも対応
- スクリーンタイムで選択アプリの合計10分ごとに粒を追加。勉強アプリは無料5つ・Pro無制限、控えたいアプリの黒い石は無料でも無制限（下記の配布前確認が必要）
- 初回に同格のiCloud同期／このiPhoneのみから保存先を明示選択。このiPhoneのみならApple Account／networkなしで全基本機能を利用
- iCloudを選び確認した場合、private CloudKitでtheme名、成果memo、記録、設定、進行中timerを同じApple Accountの対応iPhone間で同期。瓶用の集約は各端末で再構築
- 取り組み名を含めないローカル通知と、利用者データを表示せず、タップで集中を始めるホーム／ロック画面ウィジェット
- Siri・Spotlight・ショートカット・アクションボタンの「集中を始める」（ホームの開始ボタンと同じ条件）
- 集中・休憩の時間と状態だけを表示し、取り組み名・メモ・アカウント情報を含めないロック画面／Dynamic IslandのLive Activity
- 瓶と累計質量を静止画または短いGIFとして共有
- 端末で利用可能な全11種類の出荷対象保存データをversioned JSONとして手動で書き出し。ただしVersion 1.0は再import／保存先migrationに非対応
- 広告、追跡、解析SDK、自前の収集サーバーなし

継続設計の目的は、アプリへの依存や滞在時間を増やすことではありません。本人の
選択、正確な時間価値、休憩、長期的に戻りやすいことを優先します。詳しい設計契約は
[EngagementArchitecture.md](Docs/EngagementArchitecture.md)を参照してください。

## 対応環境

- iPhone（iOS 17以降）
- Xcode 26以降とiOS 26 SDK（現在のApp Store提出要件）
- XcodeGen 2.45.4

iPad専用UI、Mac、Mac Catalystには対応していません。

## 開発を始める

```sh
brew install xcodegen
xcodegen generate
open PomoGem.xcodeproj
```

`PomoGem`スキームとiPhoneシミュレータを選び、Runします。署名なしSimulatorは
CloudKitへ接続せず、専用のローカル永続ストアを使います。iCloud、通知、
モーション、StoreKit、Live Activityの最終確認は実機で行ってください。Version 1.0のWidgetは
account-neutralな集中開始の導線だけを表示し、タップすると固定の`pomogem://focus/start`
（medium widgetは時間ボタンだけが`?minutes=25|45|60|90`で始め、瓶と見出しは`pomogem://home`）で
アプリを開きます。アプリはホームの開始ボタンと同じ条件でだけ集中を始めます（`FocusStartEntryPolicy`）。App Shortcut「集中を始める」
（`StartFocusIntent`）も同じ要求を渡すだけです。Live Activityもaccount-neutralとし、明示的に集中を
始めたとき、または完走後に休憩を選んだときだけ、アプリ名、選択時間、残り時間、実行状態を表示します。
取り組み名、メモ、質量、Apple Account、CloudKit由来の内容は渡しません。設定から端末ごとに無効化でき、
更新に独自serverやActivityKit pushを使いません。

`project.yml`がXcodeプロジェクト設定の正本です。変更後は`xcodegen generate`を実行し、
生成された`PomoGem.xcodeproj`も同じ変更としてコミットします。

## 次期候補のスクリーンタイム連携

設定から勉強アプリと控えたいアプリを別々に選び、10分単位で記録します。黒い石は瓶の障害物として
黒同士だけでまとまり、勉強時間や共有画像には含めません。アプリの選択と黒い石は端末内だけに保存します。
端数・通知遅延・タイマーとの二重加算回避の扱いは[仕様と実機確認](Docs/ScreenTimeGems.md)を参照してください。

この機能は既存配布版への搭載を示しません。アプリ本体とDevice Activity Monitor拡張のFamily Controls
配布権限承認、App Groupを含むprovisioning、署名済みiPhoneでの到達通知検証が出荷前に必要です。
Simulatorでbuildが通ることは、この承認や実動作の確認にはなりません。

## 検証

```sh
./Scripts/check-oss-readiness.sh
python3 Scripts/validate-site.py
xcodegen generate
xcodebuild \
  -project PomoGem.xcodeproj \
  -scheme PomoGem \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData-CI \
  build CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO
```

通常のPRでは署名なしSimulator buildとunit testを行います。40年分を実保存するsoakと
永続UI fixtureは`DEBUG`かつ明示的なテスト用環境変数でのみ有効で、Releaseには入りません。

## Appleサービスの設定

公式版は次の公開識別子を使います。これらは秘密情報ではありませんが、forkから公式版の
CloudKit、App内課金へ接続する権限は付与されません。

| 用途 | 公式版の識別子 |
|---|---|
| App bundle | `com.hinoshiba.pomogem` |
| Widget bundle | `com.hinoshiba.pomogem.widgets` |
| SwiftData同期用CloudKit container | `iCloud.com.hinoshiba.pomogem` |
| Non-Consumable IAP | `com.hinoshiba.pomogem.pro.lifetime` |

Version 1.0では、Apple Account切替時の安全境界を実機で証明できていないレア抽選台帳と、
アプリ内からのCloudKit一括削除を出荷経路から無効化しています。通常のtheme名、成果memo、集中記録、
設定、進行中timerのprivate iCloud同期は、初回にiCloudを選択して確認した場合だけ有効です。選択時と
各launch／resumeでonlineのApple Account確認を行い、別account／通信不可では保存済みdataを消さず
fail closedにします。「このiPhoneのみ」はiCloudへ自動switch／uploadせず、Apple Account／networkなしで
利用できます。保存先はVersion 1.0では変更できず、app削除・再installでlocal記録は失われ、JSONは
再importやmigrationには使えません。

iCloudの画面公開前には、サーバーで観測したリセット履歴以上の世代が端末へ届いていることも
期限付きで確認します。全記録の同期完了を待つ機能ではありません。iCloud選択時の「表示中の記録を
リセット」は記録保護のため一時的に利用できず、local-onlyでは引き続き利用できます。

「保存領域を確認できません」などのエラーの原因と実機確認手順は、
[iCloud同期のトラブルシューティング](Docs/iCloudSyncTroubleshooting.md)を参照してください。

署名に使うApple Developer Teamはリポジトリへ固定せず、Xcodeのローカル設定または
`xcodebuild DEVELOPMENT_TEAM=<Team ID>`で指定します。forkを配布する場合は`project.yml`、
`Shared/IntegrationConstants.swift`、
`PomoGem/Core/CloudSyncMonitor.swift`、entitlements、StoreKit設定、Web URLを自分の
識別子へ置き換えてください。製品名、アイコン、マーケティング画像も
[商標・ブランド方針](TRADEMARKS.md)に従って置き換える必要があります。

証明書、秘密鍵、`.p12`、provisioning profile、App Store Connect API key、Keychain、
署名済みarchiveはリポジトリへ追加しません。公式版のローカルArchiveとApp Storeへの
アップロードは[リリース手順](Docs/RELEASING.md)を正本とします。

## 開発中の保存先切り替え

SettingsからのiCloud有効化・解除を開発中です。有効化ではiCloudのデータを使って端末側を
置き換え、解除ではiCloudを端末へコピーして検証し、cloud側を残します。二つのデータを自動で
結合しません。通常のDebug／Releaseでは、複数端末間の競合を防ぎきれないため、端末データによる
iCloudの置き換えと、受付済み・別端末の置き換えの復旧再開を一時的に禁止しています。
置き換え開始前の取消しは可能です。停止中も記録と復旧用コピーを保持します。
画面で案内する再起動の際にapp自体を削除しないでください。

この機能はアップロード済み1.0.1 (7)に含まれず、上記の既存版の制約とは区別します。
[仕様と検証範囲](Docs/StorageModeTransfer.md)に成功済みのUI・source試験と残る実機・schema・release gateを
記録しています。実験用の実機試験で通った置き換え経路を、通常アプリで利用できるとは扱いません。
複数端末に関する制約は[複数端末の安全性](Docs/MultiDeviceCloudSafety.md)を参照してください。

## GitHub Pages

`http_dists/`はビルド不要の静的サイトです。Pagesの公開元をGitHub Actionsにすると、
`main`へのサイト関連ファイルのpush時に公開前検査を行い、そのフォルダだけを自動配信します。
必要に応じてActions画面から手動実行もできます。Pagesは公式repository IDで実行先を制限し、
リポジトリ名が変わっても同じ配信先を使用します。[ソースコード](https://github.com/hinoshiba/pomogem)は
公開されています。公開PRには学習履歴や設定画面の個人情報を含めないでください。
署名を伴うリリース手順とは別に、[Xcode Cloudでのビルド検証](ci_scripts/README.md)を用意しています。
製品サイトは日本語・Englishを同じページで切り替え、案内とポリシーへアンカーで移動します。

- 製品サイト: <https://pomogem.hinoshiba.com/>
- 製品サイト（English）: <https://pomogem.hinoshiba.com/?lang=en>
- Privacy Policy: <https://pomogem.hinoshiba.com/#privacy>
- Support: <https://pomogem.hinoshiba.com/#support>

URLを変える場合は、Webのcanonical/OG、`.github/workflows/pages.yml`、`project.yml`、
`PomoGem/App/AppLinks.swift`、App Store metadataを同時に更新してください。

## OSS運用

- 不具合・機能提案: GitHub Issues
- 脆弱性・プライバシー漏えい: [SECURITY.md](SECURITY.md)の非公開手順
- コントリビューション: [CONTRIBUTING.md](CONTRIBUTING.md)
- データフロー: [PRIVACY.md](PRIVACY.md)
- 初回公開手順: [OSS_PUBLISHING.md](Docs/OSS_PUBLISHING.md)
- 商用配布ライセンス監査: [LICENSE_AUDIT.md](Docs/LICENSE_AUDIT.md)

## 免責事項

本サイトならびに本サイトで紹介・公開しているアプリケーション、コンテンツ、成果物およびソースコード等は、制作者が個人(hinoshiba)として制作・提供しているものです。

これらは制作者が所属する組織・団体とは関係なく、所属組織・団体の公式な見解、製品、サービスまたは活動を示すものではありません。

本サイトおよび本アプリケーション等に関するお問い合わせ、サポートその他の責任は制作者個人が負うものであり、所属組織・団体はこれらの提供・運営には関与しておりません。

本サイトまたは本アプリケーション等の利用により生じた損害については、法令上認められる範囲において、制作者は責任を負わないものとします。

## ライセンス

| 対象 | 条件 |
|---|---|
| ソースコードと通常文書 | [MIT License](LICENSE) |
| Zen Maru Gothic | SIL Open Font License 1.1（[LICENSE-fonts.txt](LICENSE-fonts.txt)） |
| 「ポモジェム」「PomoGem」の名称、ロゴ、アプリアイコン、生成背景、Store／Web向けマーケティング画像 | MIT対象外。Copyright 2026 hinoshiba. All rights reserved. |

同梱された未改変のブランド素材は、このリポジトリの取得・fork、ローカルでのbuild／test、
CI、code review、contributionに必要な範囲に限り保持・複製できます。この限定許諾は、素材を
含むアプリ、Webサイト、配布package、公開build artifactの再配布や、公式版と誤認させる
利用を許可するものではありません。改変版アプリを配布する前に、ブランド素材を自作物へ
置き換えるか、権利者の書面による許可を得てください。

適用範囲と開発用の限定許諾は[ASSET_LICENSES.md](ASSET_LICENSES.md)、名称・表示の扱いは
[TRADEMARKS.md](TRADEMARKS.md)、その他の利用物は
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)を参照してください。
