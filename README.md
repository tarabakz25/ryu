# ryu

Transformer を使わずに、かな漢字変換の同音語の選び分けを良くするための仕組みです。コーパスから「語の組×距離区分」ごとの重み（PMI）を数えて表にし、従来のラティス変換（Mozc・AzooKey 型）のコストに足します。学習は行わず、数えるだけで作ります。

```
コスト = 従来のコスト − λ × Σ m[bucket(d)] · T[前の語, 後の語, bucket(d)]     d ≤ 16
bucket: 1 / 2 / 3 / 4–5 / 6–8 / 9–16
```

いまは my-ime（OriginalIME）の変換器から記録した候補を使い、表の方式を SimHash ムード変換とオフラインで比べる段階です。方式・データ・測定結果は [docs/design.md](docs/design.md) にあります。

## 構成

| 場所 | 内容 |
|---|---|
| `crates/ryu-core` | 語彙・分割器・表の形式・枠の推定と候補の並べ替え（実行時もこれを使う） |
| `crates/ryu-cli` | `ryu` コマンド：vocab / count / merge / table / prune / inspect / query / eval / tune / train / fit |
| `python/` | コーパス取得、同音語集合、語彙の頻度、評価ケースの記録（uv） |
| `mac/` | Swift 版：同じ変換器（Mozc ラティス＋表の並べ替え）と macOS の IME（[docs/mac-ime.md](docs/mac-ime.md)） |
| `scripts/sweep-table.sh` | 表のパラメータを総当たりし、dev で調整して dev / validation を表示 |
| `data/`（git 管理外） | コーパス・中間ファイル・表・評価ケース |

## 作り方

前提：Rust（edition 2024）、uv、隣に `my-ime`（評価ケースの記録用）と、Mozc OSS 辞書（既定は `../ai-ime/vendor/mozc/src/data/dictionary_oss`）。

```sh
cargo build --release
cd python && uv sync && cd ..

# 1. 同音語集合とコーパス（FineWeb2 は先頭から 15GB まで）
uv run --project python python python/homophones.py
uv run --project python python python/fetch_corpus.py wiki
uv run --project python python python/fetch_corpus.py fw2 --max-gb 15
# FineWeb2 Edu Japanese（短い文書・ノイズ除去済み、ODC-By）。1ファイル約240MB
uv run --project python python python/fetch_corpus.py fw2edu --limit-files 20

# 2. 語彙（頻度は MeCab/UniDic で 1GB の標本から）
uv run --project python python python/vocab_counts.py data/corpus/wiki data/corpus/fw2 --sample-gb 1
./target/release/ryu vocab --counts data/surface-counts.tsv --homophones data/homophones.tsv \
  --extra ../my-ime/resources/english-frequency.tsv --out data/vocab.bin

# 3. 数えて表にする
./target/release/ryu count --vocab data/vocab.bin --out data/counts/all data/corpus/*/*.txt.zst
./target/release/ryu merge data/counts/all --min-count 3
./target/release/ryu table --vocab data/vocab.bin --counts data/counts/all \
  --min-count 10 --k0 10 --epsilon 1.0 --out data/table.ryu

# 4. 中身を見る
./target/release/ryu inspect data/table.ryu --word 洗濯
./target/release/ryu query --table data/table.ryu --left "摂氏を華氏に" --right "する" --cands 変換,返還
```

## 評価

```sh
# my-ime の変換器（ORIGINAL_IME_DUMP 対応版）で候補を記録
(cd ../my-ime && scripts/build-converter.sh && cargo build --release --example beam_candidates)
uv run --project python python python/dump_cases.py

# dev だけで調整し、validation で確かめる。64件は最後に1回だけ。
./target/release/ryu tune --table data/table.ryu --out data/params.json data/cases/dev.jsonl
./target/release/ryu eval --table data/table.ryu --params data/params.json data/cases/validation.jsonl
./target/release/ryu eval --table data/table.ryu --params data/params.json data/cases/homophones64.jsonl
```

`ryu eval` は、セットごと・種類（word / phrase）ごとに次の値を百分率の表で出します。
- 「辞書のみ」「SimHash（ムード順位の先頭）」「表の方式」の正解率
- 正解が候補の中にある割合（reach）
- 表の誤りの内訳
  - unreachable：正解が候補にない
  - kana：かなと漢字の表記違い
  - kanji：別の漢字
- 1件あたりの処理時間

JSON で欲しい時は `--json` を付けます。ファイルに書き出すオプションもあります。
- `--differences`：SimHash と表の結果が分かれたケース
- `--errors`：表が間違えたケースすべて

### Rust 版の変換器で記録する（macOS なしで、advent でも動く）

```sh
# Mozc OSS 辞書を data/mozc/ に置く（dictionary00..09.txt, connection_single_column.txt, id.def）
./target/release/ryu convert せんたくきにいれる          # N-best と同音語の枠を表示
./target/release/ryu record --out data/cases-rust/dev.jsonl data/cases/dev.jsonl   # 記録済みケースの読みから作り直す
./target/release/ryu record --out data/cases-rust/edu400k.jsonl data/cases/edu400k-source.jsonl
./target/release/ryu eval --table data/table.ryu --params data/params-rust.json data/cases-rust/validation.jsonl
```

Swift 版との違いと、使い分けは `docs/design.md` の「Rust 版の変換器」にあります。

### 間違えたところで表を直す

```sh
# 採用：コーパスの文から評価と同じ形のケースを作って直す（dev・validation・64件で確かめる）
#   1. advent など：Edu コーパスの段落に fugashi で読みを付け、40万件のケースを作る（5%は edu-check）
uv run --project python python python/make_cases.py --source fw2edu --name edu --rate 0.012 \
  --limit 400000 --out data/cases/edu400k-source.jsonl
#   2. Mac：my-ime の変換器で候補を記録する（data/cases/edu400k.jsonl）
uv run --project python python python/dump_cases.py --source data/cases/edu400k-source.jsonl
#   3. 学習し、edu-check で設定を選ぶ
./target/release/ryu fit --table data/table.ryu --params data/params.json --set edu \
  --rate 0.02 --out data/trained/edu400k-r0.02.ryu data/cases/edu400k.jsonl
./target/release/ryu eval --table data/trained/edu400k-r0.02.ryu --params data/params.json \
  --set edu-check data/cases/edu400k.jsonl

# 記録した dev のケースで直す（validation と64件で確かめる）
./target/release/ryu fit --table data/table.ryu --params data/params.json --set dev \
  --epochs 5 --rate 0.25 --out data/trained/fit.ryu data/cases/dev.jsonl
./target/release/ryu eval --table data/trained/fit.ryu --params data/params.json data/cases/validation.jsonl

# コーパスの同音語で直す（コーパスの2%で学習し、0.2%で測る）
./target/release/ryu train --table data/table.ryu --params data/params.json --out data/trained/corpus.ryu \
  --sample 0.02 --holdout 0.002 --min-new 1000 data/corpus/wiki/*.zst data/corpus/fw2/*.zst
```

結果と、どちらを採用したかは `docs/design.md` の「再学習」にあります。

## Mac の IME（Swift）

```sh
mac/scripts/build-app.sh     # 辞書を data/mozc から作り、表と params を同梱して mac/dist/Ryu.app を作る
mac/scripts/install.sh       # ~/Library/Input Methods へ。入力ソースの選択は変えない
mac/scripts/restart.sh       # 入れ直した後、動いている古いものを止める
```

システム設定 → キーボード → テキスト入力 → 編集 → ＋ → 日本語 → Ryu で追加します。設計・操作・Rust との一致の確かめ方は [docs/mac-ime.md](docs/mac-ime.md) にあります。

### 入れ方（リリースから）

ビルドせずに使う場合は、最新のリリースの `Ryu.zip` を入れます。一度入れれば、その後は新しいリリースが出るたびに自分で入れ替わります（[docs/mac-ime.md](docs/mac-ime.md) の「アップデート」）。

```sh
curl -fL -o /tmp/Ryu.zip https://github.com/tarabakz25/ryu/releases/latest/download/Ryu.zip
mkdir -p ~/Library/Input\ Methods
rm -rf ~/Library/Input\ Methods/Ryu.app        # 古い版を入れていた場合。学習とユーザー辞書は ~/Library/Application Support/Ryu にあり消えない
ditto -x -k /tmp/Ryu.zip ~/Library/Input\ Methods/
mac/scripts/restart.sh                          # 入れ直した場合（リポジトリが無ければ pkill -f 'Input Methods/Ryu.app'）
```

その後、上と同じくシステム設定で Ryu を追加します（初めての時。出てこなければログアウトしてログインし直す）。

## テスト

```sh
cargo test --workspace
(cd mac && swift test)
```
