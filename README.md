# gts.el

Emacs で Google Tasks の未完了タスクを一覧し、キーボードで追加・完了できるパッケージです。Dired に近い操作で行を移動できます。`gts.el` 1 ファイルで Google Tasks API に直接接続するため、別途 Google Tasks 用の CLI を導入する必要はありません。

## 動作環境

macOS の GNU Emacs 31.1 が対象です。ブラウザでの初回認可には、SQLite 3.40 以上を組み込んだ Emacs と、Emacs を実行している Mac 上で開けるブラウザが必要です。

## インストールと初期設定

### 1. Google Cloud で OAuth クライアントを作る

1. Google Cloud のプロジェクトで **Google Tasks API** を有効にします。
2. OAuth の同意画面を設定し、アプリケーションの種類に **デスクトップ アプリ** を選んで OAuth クライアントを作成します。外部向けのテスト公開を使う場合は、認可に使う Google アカウントをテストユーザーに追加します。
3. 発行されたクライアント ID とクライアントシークレットを控えます。 [Google のデスクトップ OAuth ガイド](https://developers.google.com/identity/protocols/oauth2/native-app)

### 2. Emacs と `.authinfo` を設定する

`M-x package-install-file RET` で [gts.el](gts.el) を選びます。`~/.authinfo` に次の 1 行を追加し、`login` にクライアント ID、`password` にクライアントシークレットを指定します。平文の `.authinfo` はファイルの権限を `0600` にします。

```netrc
machine oauth2.googleapis.com login YOUR_CLIENT_ID port gts-client password YOUR_CLIENT_SECRET
```

gts.el は `auth-sources` の検索順で `machine oauth2.googleapis.com` と `port gts-client` に最初に一致するエントリの `login` を使います。別のクライアントを選びたい場合は、`init.el` で `(setq gts-client-id "YOUR_CLIENT_ID")` を指定すると優先されます。

`auth-sources` をカスタマイズしている場合は、書き込み可能な `~/.authinfo` を検索順の先頭に置くと、下の手順で同じファイルに認可を保存できます。

### 3. ブラウザで認可する

1. `M-x gts RET` を実行します。認可が必要ならブラウザが開くので、Google アカウントを選び、Google Tasks へのアクセスを許可します。
2. Emacs に戻ると、前回のリストを開くか、タスクリストの選択画面を表示します。
3. 再起動後も認可を使うには `M-x gts-save-authorization RET` を実行して保存を承認します。リフレッシュトークンは `auth-source` を通じて、同じホストとログインの `port gts-refresh` の項目として保存されます。

ブラウザの応答待ちは `M-x gts-cancel-authorization` で取り消せます。認可だけを始めるには `M-x gts-authorize` を使います。

## タスクを操作する

一覧には未完了タスクの期限とタイトルが表示されます。`M-x gts` は、Emacs を再起動した後も前回選んだリストを開きます。記憶がない場合や前回のリストを取得できない場合は、取得できたタスクリストから選びます。別のリストに切り替えるには `l` または `M-x gts-select-list` を使います。

| キー | 操作 |
| --- | --- |
| `n` / `p` | 次の行 / 前の行 |
| `g` | 現在のリストを更新 |
| `l` | 別のタスクリストを選ぶ |
| `a` | タイトルを入力してタスクを追加 |
| `d` | カーソル行を完了予定としてマーク |
| `u` | カーソル行のマークを解除 |
| `x` | 確認後、マークしたタスクをまとめて完了 |
| `q` | 一覧を閉じる |

`d` を押すと行の左端に `D` が付きます。複数行をマークしてから `x` で完了します。途中で失敗した場合は、成功済みの行を外し、残りのマークを保持します。追加や完了時に通信エラーが出た場合は、再実行の前に `g` で反映済みか確認できます。

## 認可をやり直す

外部向けのテスト公開で発行した Google Tasks のリフレッシュトークンは 7 日で期限切れになります。`M-x gts` の起動時に Google が保存済みトークンを拒否すると、ブラウザでの認可が始まります。成功後に同じクライアント ID の古い `port gts-refresh` 行を `.authinfo` から削除して、`M-x gts-save-authorization` で新しいトークンを保存します。 [Google のリフレッシュトークンの有効期限](https://developers.google.com/identity/protocols/oauth2#expiration)

## 開発

リポジトリのルートから実行します。

```sh
emacs -Q -L . -l gts.el
emacs -Q --batch -L . -l gts.el -l tests/gts-test.el -f ert-run-tests-batch-and-exit
emacs -Q --batch -L . --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile gts.el
```

実アカウントで手動確認する場合は、専用のテストリストで初回認可と保存、日本語タイトルの追加、完了、Emacs 再起動後の再取得を試します。現在の機能範囲は [初版の仕様](docs/spec.md) を参照してください。

## ライセンスと連絡先

[MIT License](LICENSE) © 2026 [chiilabo](https://chiilabo.jp/)。連絡先は [info@chiilabo.com](mailto:info@chiilabo.com) です。

日英 LP の配布 ZIP は `gts.el` と `LICENSE` を同梱します。LP 用の配布物を更新するには、リポジトリのルートで `zip -j -X lp/gts-el/gts.zip gts.el LICENSE` を実行します。
