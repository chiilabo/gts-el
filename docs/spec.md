# gts.el の仕様

## 一覧と操作

- `M-x gts` は、前回選択して開けたタスクリストを開く。記憶がない場合や前回のリストが見つからない、またはタスク取得に失敗した場合は、取得済みのタスクリストから選ぶ。タスクリスト自体を取得できなければエラーを表示する。
- `l` または `M-x gts-select-list` でタスクリストを選び直す。タイトルが重複するリストも個別に選べる。選択したリストごとに `gts-mode` のバッファを開く。選択後に一覧取得が成功したら、次回起動用にリスト ID を Emacs の設定ディレクトリの `gts-last-list.json` に記録する。
- 一覧には期限（日付）とタイトルを表示する。タスクリストとタスクは Google Tasks の ID で識別する。
- リスト一覧とタスク一覧は最後のページまで取得する。完了、非表示、削除済みタスクを一覧から除外する。Docs や Chat からの割り当てには API の既定値を使う。サブタスクは同じ表に表示する。ページ取得に失敗した場合は、既存の一覧を保持する。 [リスト一覧 API](https://developers.google.com/workspace/tasks/reference/rest/v1/tasklists/list)・[タスク一覧 API](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks/list)
- `g` は再取得、`a` はタイトルを指定して追加する。`d` はカーソル行を完了予定としてマークし、`u` は解除する。`d` と `u` は次の行へ移動する。`x` は確認後、マーク済みのタスクを順に完了する。マークは同じタスク ID の行が一覧に残る間、更新や並べ替えで保持する。
- `M-x gts-send-task` は任意のバッファの選択文字列を前回選択したタスクリストに 1 件のタスクタイトルとして追加する。空の選択は拒否し、元のバッファはそのまま使える。前回のリストが未記憶または削除済みなら選択画面を表示し、追加に成功したリストを記憶する。
- `e` はカーソル行のタイトルを編集専用バッファで開く。`C-x C-s` でタイトルだけを更新し、成功したら編集バッファを閉じる。`C-x C-k` は編集を破棄する。保存中は再送・編集・キャンセルを受け付けず、失敗時は編集内容を残して再試行できる。
- 追加またはタイトル編集、マーク済みの全タスクの完了が成功したら、開いている対象の一覧を再取得する。完了の途中で失敗した場合は処理を止め、成功済みの行を外し、失敗した行と未処理の行のマークを保持する。応答が得られない場合は `g` で一覧を再取得して反映を確認できる。 [タスク追加 API](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks/insert)・[タスク更新 API](https://developers.google.com/workspace/tasks/reference/rest/v1/tasks/patch)
- 現在の対象外は、完了解除、削除、ノート・期限の編集、リストの作成・削除、複数アカウントの同時操作、Org 連携。

## 認可と通信

- `M-x gts`、`M-x gts-select-list`、`M-x gts-send-task` は、リフレッシュトークンがない場合、または更新時に Google が `invalid_grant` を返した場合にブラウザ認可を開始する。成功後に元の操作を一度再開する。通信エラーや設定の不足はエラーとして扱う。新しいトークンの永続化は `M-x gts-save-authorization` で行う。
- 初回認可はデスクトップ OAuth、IPv4 ループバック、状態検証、PKCE S256、読み書き用 Tasks スコープを使用する。待受は `127.0.0.1` の空きポート。ブラウザの待機時間は 3 分。認可応答、拒否、キャンセル、タイムアウトで待受を終了する。 [Google のデスクトップ OAuth ガイド](https://developers.google.com/identity/protocols/oauth2/native-app)
- 初版は macOS の Emacs 31.1 を対象とし、ブラウザ認可用の乱数は Emacs が組み込む SQLite 3.40 以上の ChaCha20 から取得する。 [SQLite 3.40.0 リリースノート](https://www.sqlite.org/releaselog/3_40_0.html)
- 明示された `gts-client-id` を優先する。未設定なら、`auth-source` の netrc バックエンドで `machine oauth2.googleapis.com` と `port gts-client` に最初に一致する、`login` と `password` を持つエントリからクライアント ID を取得する。クライアントシークレットとリフレッシュトークンは、同じ ID をログインとして `gts-client` と `gts-refresh` の用途別に保存する。アクセストークンはメモリで再利用し、期限の 30 秒前から更新する。Google が新しいリフレッシュトークンを返した場合はメモリで使用し、保存コマンドを案内する。
- HTTPS で Google に非同期で接続する。HTTP リクエストのタイムアウトは 30 秒。認可コード、トークン、シークレットは診断出力に含めない。
