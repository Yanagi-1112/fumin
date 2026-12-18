# Fumin 🌙→🟠

![Fumin — 不眠・眠らないMac](docs/images/hero.png)

**不眠 — 眠らないMac。**

MacBookのフタを閉じても、中の作業を止めずに動かし続けるための小さな無料アプリ。メニューバー（画面右上の時計のあたり）に常駐していて、クリックひとつでON/OFFを切り替えられる。

## なにをするアプリ？

MacBookはフタを閉じると自動でスリープに入る。ふだんは便利な仕組みだが、困る場面がある。Claude CodeやCodexに長い作業を任せている途中。大きなファイルのダウンロード中。動画の書き出しやバックアップの最中。あるいはMacBookをフタを閉じたまま常時稼働の自宅サーバーにしたいとき。フタを閉じた瞬間、全部止まる。

Fuminは、この「フタを閉じたら寝る」をOFFにできるスイッチ。机の上でフタを閉じたまま、Macに仕事を続けさせられる。ただしカバンに入れるのは厳禁（[使うときの注意](#使うときの注意)を参照）。

## アイコンの意味

- 🌙 `moon.zzz`（通常色）= **通常モード**（フタを閉じると普通にスリープ）
- 🟠 オレンジのカップ = **スリープ無効モード ON**（フタを閉じても起き続ける）

「コーヒーを飲んで起きてる」と覚えると忘れない。

<img src="docs/images/menubar-states.png" width="540" alt="メニューバーの2つの状態（図）">

## インストール

手順は3つ。

1. [Releasesページ](https://github.com/Yanagi-1112/fumin/releases/latest)から `Fumin.zip` をダウンロード
2. zipをダブルクリックで解凍し、出てきた `Fumin.app` を「アプリケーション」フォルダへドラッグ
3. `Fumin.app` をダブルクリックで起動

初回起動時に「開発元を確認できないため開けません」と出ることがある。その場合はシステム設定 → プライバシーとセキュリティを開くと、下の方に「"Fumin"は…」という項目が出ているので、「このまま開く」を押せば起動できる。Appleの開発者登録（年間99ドル）をしていない個人アプリに必ず出る警告で、中身はこのリポジトリで公開しているコードそのもの。

<details>
<summary>自分でビルドしたい人向け（ターミナルが使える人）</summary>

```sh
git clone https://github.com/Yanagi-1112/fumin.git
cd fumin
./build.sh          # /Applications/Fumin.app を生成
open /Applications/Fumin.app
```
Xcode Command Line Toolsが必要（`xcode-select --install`）。
</details>

## 初回セットアップ（1回だけ）

スリープ設定はmacOSの深い場所にあるため、変更にはFuminへの許可がいる。初めてアイコンをクリックすると案内が出るので、「コマンドをコピー」を押して、ターミナル（Launchpadで「ターミナル」と検索）に貼り付けてEnter。Macのログインパスワードを聞かれる。入力しても画面には何も表示されないが、ちゃんと入っている。

```sh
echo "$(whoami) ALL=(root) NOPASSWD: /usr/bin/pmset" | sudo tee /etc/sudoers.d/fumin >/dev/null && sudo chmod 440 /etc/sudoers.d/fumin
```

書き込まれるのは「pmsetというAppleの省電力設定コマンドに限り、パスワードなしで実行してよい」という許可の1行だけ。それ以外の権限は与えない。

## 使い方

左クリックでON/OFFをトグル（🌙⇄🟠）。右クリック（またはControl+クリック）でメニューが開く。

<img src="docs/images/menu.png" width="380" alt="右クリックメニュー（図）">

| 項目 | 説明 |
|---|---|
| 画面をすぐ消す | 画面だけオフにする（中の作業は動き続ける） |
| フタを閉じたら画面も消す（ON中のみ） | 外部モニタ運用（クラムシェル）で、フタを閉じたらモニタも自動で暗くする |
| 再起動後も ON を維持（サーバー向け） | 既定OFF。ONにしておくと、Macの再起動やログイン後の起動時に前回のON状態を自動で復元する（持ち歩き機ではOFFのままにしておく） |
| ログイン時に自動起動 | Macを起動したらFuminも自動で立ち上げる |

離席するときの流れはこう。Fuminをクリックして🟠にして、フタを閉じる。Macは起きたまま、作業が続く。戻ってきたらフタを開けて、クリックで🌙に戻す。

常時稼働のサーバー用途で使う場合は、「ログイン時に自動起動」と「再起動後も ON を維持（サーバー向け）」を両方ONにしておく。Macが再起動してもログイン後に自動で🟠（フタ閉じOK）へ戻る。手動で🌙（OFF）にするか、メニューから「Fumin を終了」を選ぶと復元意図も解除される。

## 安全性

正体のよくわからないアプリにMacの設定を触らせるのは気持ちが悪いと思う。だから中身は全部見られるようにしてある。

- ソースコードは [`Fumin.swift`](Fumin.swift) の1ファイルのみ。外部ライブラリ依存なし。全文をこのリポジトリで公開している
- ネットワーク通信のコードは存在しない。何も送信しないし、何も集めない
- 実行するのはAppleの正規コマンド `pmset` とmacOS標準の電力管理API（IOKit）だけ。ファイルやデータには触れない
- 既定ではOFFにしたとき・終了したとき・起動したときの3か所で、必ず「普通にスリープする状態」へ戻す。スリープしないまま放置される事故を防ぐための保険（サーバー向け設定を明示的にONにした場合のみ、再起動後にON状態を復元する）
- 無料。広告なし。MITライセンス

## 困ったときの魔法の呪文

何かおかしいと感じたら、ターミナルでこれを実行すれば即・通常状態に戻る:

```sh
sudo pmset -a disablesleep 0
```

## 使うときの注意

フタを閉じていてもMacは動いていて、熱を出す。カバン・引き出し・布団の上は厳禁。硬くて風通しのよい机かスタンドの上で、電源アダプタにつないで使うこと。持ち歩き用のMacBookでは「再起動後も ON を維持（サーバー向け）」をOFFのままにしておくこと。

## アンインストール

```sh
osascript -e 'quit app "Fumin"' 2>/dev/null
rm -rf /Applications/Fumin.app
sudo rm -f /etc/sudoers.d/fumin
```

## 仕組み（技術メモ）

- ON: `sudo -n pmset -a disablesleep 1`（フタ閉じスリープ無効化）＋ IOKit の電力アサーション（`IOPMAssertionCreateWithName` で `PreventUserIdleSystemSleep` / `PreventSystemSleep` / `PreventDiskIdle` をインプロセス取得。`caffeinate` のような子プロセスを常駐させず、異常終了時は `powerd` が自動で解放する）
- OFF / 終了（`SIGTERM` / `SIGINT` 含む）: アサーションを即解放し、直列キューで `pmset -a disablesleep 0` に戻す
- 起動時: 既定では必ず `disablesleep 0`（通常モード）へ安全化。「再起動後も ON を維持（サーバー向け）」がONかつ前回ONのまま再起動・異常終了した場合のみ自動でONを復元する（手動OFF・メニュー終了では復元フラグを解除）
- 画面消し・フタ開閉監視: `IOPMrootDomain` の `kIOGeneralInterest` 通知によるイベント駆動で `AppleClamshellState` の変化（開→閉）を検出し、非同期に `pmset displaysleepnow` を実行（OFF中や機能無効時は監視ポートを破棄し、ポーリングもタイマーも一切動かさない）。キーボード・マウスに触れると画面は復帰する
- 状態整合性: `IOPMrootDomain` の `SleepDisabled` を直接参照して不要な `sudo` 実行を省き、スリープ復帰時（`didWakeNotification`）やメニュー表示時に外部変更とのズレを検知・同期する

## 動作環境

macOS 13 (Ventura) 以降。Apple Silicon・Intel両対応（ユニバーサルバイナリ）。

## ライセンス

[MIT](LICENSE)
