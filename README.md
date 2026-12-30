# TinyRadi for iOS 6
radikoを最小限のUIで聴く、脱獄済みiOS 6端末向けのネイティブアプリ。Chrome拡張機能の[TinyRadi](https://github.com/yyya-nico/TinyRadi)をObjective-Cで書き直したものです。

iPod touch (第4世代) / iOS 6.1.6で動作を確認しています。

## できること
- 現在地で聴ける局のライブ再生 (エリアフリーとタイムフリーは非対応)
- 番組表、番組詳細の表示
- 横向きにすると、再生中の番組だけを大きく表示
- バックグラウンド再生、ロック画面での番組表示と操作

## 必要なもの
- Mac と Xcode (27.3で確認。iOS 6のSDKは不要)
- 脱獄済みのiOS 6端末と、CydiaのOpenSSH
- USB経由で接続する場合は`iproxy` (`brew install libusbmuxd`)

OpenSSHの初期パスワードは広く知られているので、インストールしたら`passwd`と`passwd mobile`で必ず変更してください。

## ビルド
```
./build.sh
```

## インストール
```
iproxy 2222:22 &
./install.sh -p 2222 -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa root@127.0.0.1
```
引数はそのまま`ssh`に渡されます。`/Applications`に配置して起動します。アイコンが更新されないときはリスプリングしてください。

## しくみ
- 配信サーバーはTLS 1.2必須ですが、iOS 6の`NSURLConnection`と`AVPlayer`はTLS 1.0で接続します。そのため`StreamProxy`がSecure Transportで取得し、端末内 (127.0.0.1) から`AVPlayer`に渡します。
- iOS 6より後に発行されたルート証明書は`certs/`に同梱し、証明書の検証に使います。
- 現在のXcodeにはarmv7用のライブラリがないので、`build.sh`がリンク用のスタブを生成します。
- アイコンは`Icon.svg`を118×120pxと59×60pxに書き出したものです (`Icon-Small`は影なしの58pxと29px)。

## 注意
個人が作成した非公式のアプリで、株式会社radikoとは関係ありません。
