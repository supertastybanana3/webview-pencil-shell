# webview-pencil-shell

自作の Web アプリ（PWA）を iPad で全画面に開く、WKWebView の薄い殻です。

- Apple Pencil の書き込みを殻（ネイティブ）で描く: 240Hz の点（coalesced）と先読み（predicted）、線はベクターのまま、太さ一定
- 消しゴム（線ごと）、描いて止めると図形（直線・円・楕円・放物線・円弧・多角形）、囲って選択・投げ縄
- Apple Pencil Pro のスクイーズでペン ⇔ 消しゴム
- ハードウェアキーボードのキーを日本語入力より先に受け取ってページへ渡す、音声をほかのアプリの音に重ねて鳴らす

ページとのやり取りは `window.webkit.messageHandlers.sa.postMessage({...})` と `window.onNative(kind, value)`。
組み立ては GitHub Actions（`.github/workflows/build.yml`）。サイトのホスト名・合言葉・bundle id は secret から入れ、出来上がりの IPA は暗号化して置きます。
