# Mac の IME（Swift 版）

ryu の変換器を Swift で作り直し、macOS の入力ソースとして動かします。外部ライブラリは使わず、Swift と Apple のフレームワークだけで動きます。

変換の中身は Rust 版と同じです。
- 候補：Mozc OSS 辞書のラティス（`lattice.rs`）
- 候補プールと同音語の枠：`record.rs` の `span`
- 並べ替え：距離区分つき共起表（`resolve.rs`）

**同じ入力なら Rust 版と同じ出力**になることを、全件で確かめてあります（下の「Rust との一致」）。

## 構成（`mac/`、SwiftPM）

| 場所 | 内容 |
|---|---|
| `Sources/RyuKit` | 変換エンジン。辞書・ラティス・候補プール・表・分割器・並べ替え |
| `Sources/RyuInput` | ローマ字→かな、入力の状態機械（`Composer`）。IMK に依存しないのでテストできる |
| `Sources/RyuIME` | InputMethodKit のアプリ本体（`RyuInputController`、候補窓、エンジンの読み込み） |
| `Sources/ryu-mac` | 検証用 CLI：build-dict / convert / record / rank / bench |
| `packaging/`, `scripts/` | Info.plist、build-app / install / restart |

### ファイル形式

- **`RYUDICT1`（新しく作った形式）**
  - Mozc の `dictionary00..09.txt`・`connection_single_column.txt`・`id.def` を1ファイルにまとめ、mmap で読みます。
  - 作り方は `Dictionary::load` と同じ規則です。同じ読みの中は、ファイル順のまま cost で安定ソートし、値は i16 に clamp します。
  - 読みは UTF-8 のバイト順に並べ、前方一致は二分探索で絞り込みます。
  - 大きさは 63MB（130万語）、`ryu-mac build-dict` で約5秒です。
- **`RYUPAIR1`（既存の表）**
  - そのまま mmap で読みます。
  - 語彙の crawdad トライは読み飛ばします。語彙の ID がバイト順の位置であることを使い、前方一致は二分探索で引きます。そのため、トライを作り直す時間（519ms）もかかりません。

## 操作（v1）

| キー | 動作 |
|---|---|
| 英字・記号 | ローマ字からかなへ。`nn`＋母音は「ん＋な行」（konnichiha → こんにちは）と「ん＋母音」（hannei → はんえい）の両方の読みで変換し、辞書で最小コストの道が安い方を1位にする（もう一方は Space の候補に入る。`kinnen` は近年が1位、禁煙は候補）、`kk` → っ、`tch` → っち、`-,.[]/` → ー、。「」・ |
| （打つたび） | **ライブ変換**：確定済みのかな部分を変換して表示し、まだかなにならないローマ字は後ろに付ける（`kyouhak` → 今日はk） |
| （打つたび） | **入力中の候補窓**：Space で出る候補の一覧を、打っている間も開いておく。1行目（強調）が Enter で確定するもの。番号は付けず、数字キーは普通に入力される |
| 英単語 | ローマ字で読めない英単語は英語のまま出す（`react` → React、`reactwotsukau` → Reactを使う）。下の「英語の混在」 |
| Space／↓、↑ | 表示中の1位を飛ばして2位へ進み、候補窓を出す（1位がまだ表示に出ていない時は1位を選ぶ。`git` を打って「ぎt」と出ている時は git）。続けて押すと次の候補へ／前の候補へ |
| 1〜9 | 候補窓の候補を選んで確定 |
| Enter | 表示中のものを確定（末尾の n は「ん」にしてから変換し直す） |
| Esc | 候補窓を出している時は閉じる。入力中は1回目でかな表示に戻し（その入力の間はかなのまま）、2回目で消す |
| Backspace | 候補窓を出している時は閉じる。入力中は1文字消して変換し直す |
| F6〜F10、Ctrl+J/K/;/L/: | ひらがな・カタカナ・半角カナ・全角英字・半角英字に変える |
| 英数／かな | 直接入力／日本語入力に切り替える（英数の前に入力中の文字は確定する） |
| ⌘・⌥ の組み合わせ | 入力中の文字を確定してから、アプリに渡す |

入力中でない時の Space・Enter・矢印はアプリにそのまま渡します（Space は半角）。

ライブ変換は入力メニューの「ライブ変換」で、入力中の候補窓は「入力中も候補を表示」で切り替えられます（どちらも既定はオン。候補窓はライブ変換の時だけ出ます）。オフにすると、入力中はかなで表示し、Space で変換を始め（1回目は候補窓を出さずに1位を表示）、Enter でかなを確定します。

**英語の混在**
- 打ったキーを、英単語とローマ字の区間に分けます（`EnglishLexicon.split`、区間の費用の最小化）。
  - 英単語：1 − 0.01×文字数（長い語を少し優先。`swiftuide` → SwiftUIで）
  - ローマ字：0.5 ＋ かなにならず残った英字1つにつき10
- そのため、**英語になるのは、ローマ字では読めない文字が残るところだけ**です。
  - 英語になる：`react`（れあ**c**t）、`gitde`（ぎ**t**で）、`html`
  - 日本語のまま：`made`（まで）、`hatesuto`（はてすと）。英語の綴りは Space の候補に入ります。
- 打っている途中の末尾のキーは、表示には数えません。`git` は打っている間「ぎt」と表示し、Enter で git になります（`shite`（して）を打つ途中で一瞬 shit と出るような、ちらつきを避けるため）。Enter で何になるかは、入力中の候補窓の1行目で見えます。
- 大文字で始めて打った語は、ローマ字で読めても英語にします（`claudecode` は Claudeこで、`claudeCode` は ClaudeCode）。大文字は打ったまま残します。
- 小文字で打った時の表記は `packaging/english-terms.txt` に従います（react → React、nextjs → Next.js）。
- 英語に挟まれた日本語の区間は、それぞれ別に変換します。今はアプリの文脈だけを使い、隣の英語は文脈に入れていません。
- 語彙
  - `english-terms.txt`：Ryu 用に作った技術語の一覧（表記つき）
  - `english-frequency.tsv`：my-ime の英語頻度表（FrequencyWords 由来の2万語、CC BY-SA 4.0）。`RYU_ENGLISH` で替えられ、無ければ技術語だけで動きます。

**前後の文脈は、入力の始めに1回だけアプリから取ります。** ライブ変換はキーごとに変換しますが、入力中は未確定の範囲の外の文字が変わらないので、取り直しません。候補を確定してそのまま次を打ち始めた時は、確定した文字を左の文脈の後ろに足します。

**前後の文脈**
- 変換のたびに、カーソルの前後それぞれ最大128文字をアプリから取ります（`attributedSubstring(from:)`）。
- 取れないアプリでは、この IME が直前に確定した文字（最大128文字）を左の文脈に使います。これはメモリ内だけに持ち、入力先が切り替わると捨てます。
- 通信はしません。

**変換は同期で行います。** 計画では別スレッドで行う予定でしたが、測ると50文字の読みでも約1ms（評価ケースでは p95 0.2ms）でした。キー入力のたびに待つほどではないので、順番が入れ替わる問題を抱える非同期にはしていません。重いのは辞書と表の読み込み（50〜120ms）だけで、これは起動時に別スレッドで行います。読み込みが終わる前の Space では、ひらがなとカタカナだけを出します。

**同梱するもの**
- 表：`data/trained/edu400k-r0.02.ryu`
- パラメータ：`data/params-rust.json`
- 英語の語彙：`packaging/english-terms.txt`、`../my-ime/resources/english-frequency.tsv`（ライセンス文は `licenses/` に入れる）

`data/cases-rust/dev.jsonl` で比べて決めました（元の表 89.7%、Edu で直した表 90.2%）。どちらも `RYU_TABLE` / `RYU_PARAMS` で替えられます。

**入れていないもの（v1）**
- 文節の区切り直し
- 個人の学習
- 予測変換
- 英語と英語が続き、後ろの語がローマ字で読める場合（`dockerfile` → Dockerふぃぇ。`dockerFile` と打てば英語）
- 入力中のカーソル移動

## Rust との一致（2026-12-15）

| 確かめたこと | 方法 | 結果 |
|---|---|---|
| 候補・プール・枠 | `ryu record` と `ryu-mac record` を、validation と dev の 4,000件で比べる（`python/compare_records.py`。値は 1e-4 以内） | **4,000/4,000 一致** |
| 並べ替え（Rust 系の記録） | `ryu eval --predictions` と `ryu-mac rank --predictions` を `cases-rust/validation`（edu400k 表）と `cases-rust/dev`（元の表）で比べる。どちらも `params-rust.json` | **2,000/2,000、2,000/2,000 一致** |
| 並べ替え（AzooKey 系の記録） | `cases/validation`＋`homophones64` を `params.json` で比べる。英語で区切られた区間の前後スイープを含む | **2,064/2,064 一致** |

- Rust 側の `total_cmp` は −0.0 を +0.0 より下に並べます。Swift ではこれを `isTotallyOrdered` で同じにしました。
- 同点の候補は、ヒープの状態番号の小さい方を先にします。どちらも Rust の順序と同じにしてあります。
- 64件は、すでに測ってある方式（表 C）を一致の確認のために通しただけです。この結果で何かを選んだり調整したりはしていません。

### 速さ（M4 Max）

| 項目 | 値 |
|---|---|
| 読み込み（辞書＋表、SHA-256 の検証込み） | 40〜120ms |
| 読みから並べ替えまで（validation） | p50 0.14ms・p95 0.21ms |
| 50文字の読み | 約1ms |
| 記録済みのプールを並べ替えるだけ | p50 約100µs（Rust は 20µs） |

並べ替えだけで見ると、Rust の約5倍かかっています。文字列の正規化と分割の割り当てが多いためですが、IME では無視できる大きさです。

### 読みから通した精度（`ryu-mac bench`、edu400k 表＋`params-rust.json`）

| | 辞書のみ | 並べ替え後 |
|---|---:|---:|
| validation | 84.5% | 88.2% |

## 気づいたこと

「きょうはいいてんきですね」を文脈なしで変換すると、1位が「今日はイイ天気ですね」になります。辞書の1位は「いい天気」で、Rust 版も同じ結果です。

「イイ天気」は表の語彙に1語として入っておらず、分割すると未知のカタカナ（重みなし）になります。そのため表の評価で負けず、margin を越えてしまいます。原因は表記の揺れ側の扱いで、`design.md` の「表記の揺れ」と同じ種類の問題です。

## 検証の手順

```sh
cd mac && swift test                               # エンジン14件・入力26件
.build/release/ryu-mac build-dict ../data/mozc dist/ryu.dict
.build/release/ryu-mac record --dict dist/ryu.dict --out /tmp/swift.jsonl ../data/cases/validation.jsonl
../target/release/ryu record --dict ../data/mozc --out /tmp/rust.jsonl ../data/cases/validation.jsonl
uv run --project ../python python ../python/compare_records.py /tmp/rust.jsonl /tmp/swift.jsonl
.build/release/ryu-mac rank --table T --params P --predictions /tmp/s.jsonl CASES
../target/release/ryu eval --table T --params P --predictions /tmp/r.jsonl CASES
dist/Ryu.app/Contents/MacOS/Ryu --self-test        # 同梱物の読み込み、文脈で「洗濯する／選択する」が変わること、react → React
```
