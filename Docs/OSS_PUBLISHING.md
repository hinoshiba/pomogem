# 公開リポジトリの運用と初回公開の記録

[現在のリポジトリ](https://github.com/hinoshiba/pomogem)は公開されています。
署名情報、資格情報、個人データはチェックアウトの外で管理してください。
公開前にステージした差分、コミットの作者・コミッター、PR本文、ログと成果物を確認します。
`AppStore/configuration.yml` の `oss_publication.repository_visibility` は `public` です。
PagesはリポジトリIDで公開先を制限します。

## 初回監査の記録（2026-09-06）

公開対象のsource/configから、秘密鍵、API token、`.p12`、`.p8`、provisioning profile、署名identityは
見つかっていません。projectのbuild設定には実Team selectorを置かず、Archive検証helperにだけ期待する
Team IDを固定しています。Team ID、CloudKit container、bundle ID、IAP product IDは署名済みappや
Store listingから確認できる公開識別子で、credentialではありません。

初回公開前の生成物の退避とGit初期化は [当時の記録](LEGACY_RELEASE_PROVENANCE.md) を参照してください。
既存のリポジトリを再初期化したり、履歴を捨てたりしません。別の履歴を取り込む前には、
対象の全ファイルとコミットの作者・コミッターも監査してください。

## 公開用の連絡先とコミット

公開するサポート連絡先は`support@hinoshiba.com`です。maintainerのcommit／annotated tagには
公開承認済みの`kai.openclaw01@gmail.com`を使用できます。過去のcommitと公開監査記録に含まれる
この完全一致アドレスも公開対象です。サポート連絡先としては使用しません。
過去の作者identityにある`s.k.noe@hinoshiba.com`も公開承認済みとして保持します。
外部contributorの公開用メールとGitHubのnoreply identityは、サポート連絡先とは別に検査します。
未承認の個人用メールproviderのアドレスは引き続き検出し、GitHubのnoreply identityを案内します。
PRでは現在のファイルと新規commitのidentityを検証し、履歴全体の監査は独立して実行します。
過去の監査結果や履歴の変更に関する記録はrepository外で管理します。

## 初回公開の参考手順（既存repositoryでは再初期化しない）

1. Xcodeでこのprojectを閉じ、`DerivedData*`、`Artifacts/`、すべての`xcuserdata`をrepository外へ
   退避する。`.gitignore`は第二防線であり、公開候補folderへ個人用状態を残さない
2. `./Scripts/check-oss-readiness.sh`を通す
3. `python3 Scripts/validate-site.py`を通す
4. `xcodegen generate`後にprojectが再生成できることを確認し、再作成された`xcuserdata`があれば
   repository外へ退避してreadiness checkを再実行する
5. `git init -b main`を実行
6. `git add .`ではなく、公開対象をallowlistでstageする

現在の公開対象は次のルートに限定します。

```text
.github/  AppStore/  Brand/  Docs/  Scripts/  Shared/  ci_scripts/
PomoGem/  PomoGemTests/  PomoGemUITests/  PomoGemWidgets/  PomoGemScreenTimeMonitor/
http_dists/  project.yml  PomoGem.xcodeproj/
README.md  AGENTS.md  LICENSE  LICENSE-fonts.txt  PRIVACY.md
SECURITY.md  CONTRIBUTING.md  CODE_OF_CONDUCT.md
TRADEMARKS.md  ASSET_LICENSES.md  THIRD_PARTY_NOTICES.md  .gitignore
```

7. `git status --short --ignored`で、将来生成された`DerivedData*`、`Artifacts/`、xcuserdataが
   ignoredになることを確認する。現時点の公開候補folderには実体を残さない
8. `git diff --cached --stat`と`git ls-files`を人が全件確認
9. staged contentへsecret scannerを実行
10. 最初のcommit後、remoteへpushする前に`./Scripts/check-oss-readiness.sh`をもう一度実行し、
   tracked fileとfull blob historyのscanを通す

`--release`はApp Store提出用の追加gateです。App Store ID、screenshot、公開済みURL、解消済みの
release blockerまで要求するため、初回OSS公開だけを目的にした未初期化folderでは使いません。

資格情報の混入が疑われる場合は、公開の場に値やログを貼らず、[非公開の報告手順](../SECURITY.md)を使います。
管理者は影響範囲を調べ、流出した資格情報の失効・再発行を優先します。履歴や公開成果物への対処は
影響する利用者や共同作業者を確認してから判断します。

## GitHub repository設定

- Private Vulnerability Reportingを有効化
- `main`のforce pushとdeleteを禁止
- PR、iOS CI、OSS readinessをrequired checkにする
- Pages sourceをGitHub Actionsにする
- `main`へのサイト関連ファイルのpushでPages workflowを自動実行し、手動実行も許可する
- `http_dists/CNAME`の`pomogem.hinoshiba.com`をcustom domainとして設定し、DNS検証後にHTTPSを強制する
- `github-pages` environmentを使い、deploy jobだけに`pages:write`と`id-token:write`を許可
- CodeQLのSwift default setupが利用できる場合は有効化
- DependabotのGitHub Actions updateを有効化
- branch protectionをmaintainerにも適用するか明示的に決める

## 公開直前の人手確認

- Support emailとGitHub profileをWebへ公開してよい
- MIT Licenseの権利者表記が正しい
- brand assetをMIT対象外にする方針が意図どおり
- AI支援生成assetのorigin、hash、配布条件が`ASSET_LICENSES.md`にある
- screenshotやissue templateに実際の学習theme、顧客名、案件名がない
- App Store candidateとpublic sourceが同じversion/commit
- Pagesの全URLがHTTPS 200で、redirect・placeholder・Mac対応表記がない
