# AVIFConverter

macOS用の静止画変換CLI。Swift 6からImage I/O、Core GraphicsとlibavifのC APIを呼び、libaomでAV1をエンコードします。実行時に外部コマンドを起動しません。既定設定は非可逆です。アーカイブでは原本とバックアップを残してください。

## ビルド

macOS 26以降、Swift 6、macOS 26以降のSDKとHomebrewが必要です。動作確認環境はApple Silicon、macOS 27.4、Swift 6.4.4、libavif 1.4.2、aom 3.15.3。使用したHomebrewバイナリはmacOS 27向けです。26では対応するビルドのライブラリが必要で、実行は未確認です。

```sh
brew install libavif aom pkgconf
pkg-config --modversion libavif
swift build -c release
swift test
export PATH="$PWD/.build/release:$PATH"
```

既存のXcodeプロジェクトでもビルドできます。Xcode 27.2、Release、署名なしで確認しました。Xcode側のターゲット名はAVIFConverter、検索先は /opt/homebrew と /usr/local です。配布先でも互換性のある動的ライブラリが必要です。

## 操作

```sh
avifconverter info input.heic
avifconverter convert input.heic -o output.avif --verify full
avifconverter info output.avif
cat input.heic | avifconverter convert - -o - > stream.avif
avifconverter batch ./originals -o ./compressed --jobs 2 --threads 5 2> batch.log
avifconverter convert input.png -o detail.avif --quality 75 --yuv 444 --depth 12
```

ファイル出力は既存パスを上書きしません。標準出力への変換では診断をstderrに送ります。シェルの `>` は実行前に出力先を切り詰めるため、必ず新しいパスを指定してください。ショートカットでは終了コード0のときだけ出力を保存してください。

|オプション|既定値|範囲|
|---|---|---|
|--max-megapixels|制限なし|0.000001以上の十進数（1 MP = 1,000,000画素）|
|--max-width|制限なし|表示上の最大幅、正の整数（px）|
|--max-height|制限なし|表示上の最大高さ、正の整数（px）|
|--max-long-edge|制限なし|最大長辺、正の整数（px）|
|--quality / --gain-quality|64 / 80|0〜100|
|--speed|5|0〜10|
|--depth / --gain-depth|10 / 10|8、10、12|
|--yuv / --gain-yuv|420 / 444|420、422、444。Gain Mapのみ400も可|
|--hdr-mode|auto|auto、gainmap、pq|
|--gain-scale|2|1〜64。各辺を整数除算、最小1画素|
|--verify|header|header、full|
|--jobs|2（CPU数以下）|batchのみ、1〜論理CPU数|
|--threads|論理CPU数 ÷ jobs の整数部|1以上。jobsとの積は論理CPU数以下|

[avifenc 1.4.2の実装](https://github.com/AOMediaCodec/libavif/blob/v1.4.2/apps/avifenc.c)と同じくqualityとqualityGainMapに値を直接渡します。量子化パラメータへの換算はlibavifに任せます。アルファ品質は100。品質100でも色変換やサブサンプリングを含む工程全体の可逆性は保証しません。

## 解像度

`convert` と `batch` は既定で入力解像度を維持します。画質（`--quality`）は解像度とは独立です。上限を明示し、元画像が上限を超える場合だけ縮小します。拡大や切り抜きは行いません。

```sh
avifconverter convert - -o - --hdr-mode pq --speed 5 --quality 75 --depth 10 --yuv 444 --verify full
avifconverter convert input.heic -o photo.avif --max-megapixels 16
avifconverter convert input.heic -o preview.avif --max-long-edge 4096
avifconverter batch ./originals -o ./web --max-width 3000 --max-height 2400 --max-megapixels 5.5
```

- 幅と高さはExif OrientationやAVIFの回転を反映した表示方向で判定します。例えば、90度回転して表示する4000×3000の画像に `--max-width 1500` を指定すると、記録寸法は2000×1500、表示寸法は1500×2000になります。向きは保持し、Exif・XMPの画像寸法は記録寸法に合わせます。
- 複数の制限を組み合わせると、縦横比を維持しながらすべての上限に収まる最大のサイズを選びます。短辺を最も近い整数（最小1画素）に丸めた後の積で画素数を判定します。例えば `--max-megapixels 12.5` の上限は12,500,000画素です。0、負数、非有限値、1画素未満の指定はエラーです。
- メモリ保護用の上限は縮小前の入力に適用します。小さい出力を指定してもデコードには元の画像が必要で、上限を超えるとエラーで終了します。バッチの再開時は4つの制限も照合します。
- SDRはCore Graphicsの高品質補間で16ビットの出力バッファに直接描画します。HDRはCore Imageで高品質な縮小を行い、PQへ描画します。Gain Mapの生成時は同じ範囲・寸法のSDRとHDRを使います。既存のSDRベースAVIFはlibavifで画素面を縮小し、マップを出力寸法と `--gain-scale` に合わせます。

## HDRの表示方式

標準の `--hdr-mode auto` はPQのPNGをPQで保存し、その他のHDR入力にはGain Mapを使います。`--hdr-mode gainmap` はSDRベースとISO Gain Mapを格納します。標準読み込みでSDRが表示されるアプリ向けには、`avifconverter convert input.heic -o output.avif --hdr-mode pq --verify full` でHDRを直接記録できます。PQはBT.2020の10または12ビットで、SDR表示時の明るさはビューアのトーンマッピングに依存します。PQ出力ではGain Map用の品質・サイズ設定は使いません。SDR入力はSDRで保存します。

## 入力と処理

- 対象はHEIC/HEIF、JPEG、PNG、TIFF、WebP、AVIFの単一静止画。アニメーション、複数ページ、連写を含む複数画像は拒否します。Image I/Oが扱えるコーデック・プロファイルに依存します。
- Decoder.swift は符号化形式、色空間のPQ/HLG特性、ヘッドルーム、Apple/ISO補助画像を調べます。AVIFではlibavifのCICPも参照します。infoのICCサイズはImage I/Oが構成したプロファイルを含む場合があります。AVIF以外では生のCICPや元のXMPパケットの有無を常に取得できません。
- SDRはGain Mapを作りません。sRGB、Display P3は伝達特性13、原色1または12。その他の対応RGB SDRはICCを保持して原色と伝達特性を未指定にします。グレースケール、CMYK、浮動小数点などはRGBに変換する場合があります。
- [AppleのAdaptive HDR解説](https://developer.apple.com/videos/play/wwdc2024/10177/)のとおり、ISO方式はHDRとSDRの比を対数で表し、再構成に必要なパラメーターを持ちます。従来のApple補助画像とは格納方法・補正情報が異なるため、バイト列の互換性を仮定しません。HEIC等では元のSDRベースを使い、Image I/OのDecodeToHDRで復元した画像との組から再計算します。元のヘッドルーム値や補正曲線の完全な複製ではありません。
- PQ/HLG入力からGain Mapを作る場合はDecodeToSDRを使います。HDR側は共有のCIContextでBT.2020 PQの16ビットRGBAに直接描画し、ハイライトの圧縮を防ぎます。GainMap.swift でavifRGBImageComputeGainMapを呼び、ISO 21496-1のGain Mapを作ります。[libavifの再構成処理](https://github.com/AOMediaCodec/libavif/blob/v1.4.2/src/gainmap.c)はICC付き画像を拒否するので、新規生成するHDRには標準のCICPを使います。復元不能、SDR取得失敗、有効なHDRヘッドルームなしの場合はエラーです。OSが認識しない独自HDR形式の検出は保証できません。
- SDRベースのGain Map付きAVIFでは、デコード済みのマップと補正情報を再利用し、指定が異なるときのみサイズや画素形式を変換します。再圧縮は発生します。HDRベースの逆方向マップには対応しません。既存ICCを維持したAVIFはビューアによってHDR再構成できない場合があります。
- Metadata.swift はImage I/OのExif、GPS、TIFF、ExifAuxをシリアライズします。Exif用にメモリ上で1画素のJPEGを作りAPP1からTIFFを取り出し、寸法を補正します。写真本体の中間ファイルは作りません。XMPはImage I/Oのメタデータから再構成し、古い色指定などを除去します。画素を回転せずExifからlibavifに回転・反転を設定させます。独自タグ、MakerNote、埋め込みサムネイル、編集履歴、巨大なExif、すべてのXMP名前空間の保持は保証できません。位置情報も出力に残るので共有に注意してください。

## 検証と再開

Codec.swift は公開前に出力を再解析し、寸法、深度、色指定、アルファ、向き、ICC、Exif、XMP、マップの寸法と補正値を検証します。比較対象は変換後に書き込む予定のデータです。fullはさらに画像とマップの全画素をデコードします。元写真との見た目や全タグの意味的一致は検証しません。

Batch.swift は入力と出力を別ツリーに限定し、シンボリックリンクをたどらず、例として sub/a.jpg を sub/a.jpg.avif にします。進捗、個別エラー、時間、出力÷入力のサイズ比をstderrに出します。失敗があると終了コード1になります。

- 検証後に同じディレクトリの隠し.partialへ書き、拡張属性に入力・設定・出力のSHA-256照合値を保存し、排他的renameで確定します。拡張属性と排他的renameが使用可能なファイルシステムが必要です。
- Ctrl+Cで中断後、同じコマンドで再開します。照合が一致する出力だけをスキップします。残った.partialは対象外です。属性消失、内容変更、設定変更時は衝突エラーになります。設定を変える場合は新しい出力先を使用してください。
- Swift TaskGroupで同時処理数を制限し、各画像でautoreleasepoolを解放します。1画像あたり上限は1億画素と物理RAM÷192÷jobsの小さい方です。これは96バイト/画素を想定した概算で、RSSの強制上限ではありません。入力・出力データはメモリ上に保持します。大きな画像では --jobs 1 を推奨します。描画先は画像固有のlibavifバッファに直結し、CGContextは画像ごとに生成します。HDR描画ではCIContextを共有し、中間バッファのキャッシュを無効にしています。

## テストと測定

`swift test` でsRGB、半透明PNG、Display P3、Orientation 6、撮影日時、GPS、カメラ名、XMP、メタデータなしAVIF、破損入力、再開・改変検出、PQ/HLG HEIC、ISO Gain Map付きHEICとAVIFを確認します。解像度制限の組み合わせ、端数処理、表示方向、縮小後のメタデータ、設定変更時の再開拒否も確認します。HDRはCore Imageで合成し、libavifでマップを適用して再構成まで確認します。別途TIFF、WebP、標準入出力、12MP JPEGの変換も実行しました。

Apple Silicon（論理CPU 10、RAM 24 GiB）でRelease版を /usr/bin/time -l で各条件1回測定。4032×3024の規則的な縞模様のJPEG 2枚（sRGBとDisplay P3）を使用しました。

|jobs × threads|検証|実時間|最大RSS|出力/入力|
|---|---|---:|---:|---:|
|1 × 10|header|0.90秒|479 MiB|1.14%|
|2 × 5|header|0.79秒|654 MiB|1.14%|
|2 × 5|full|0.80秒|678 MiB|1.14%|

合計1,948,152バイトから22,170バイト。単純な合成画像のため実写の圧縮率や処理速度の予測には使えません。小さい入力では逆に出力が大きくなることがあります。

**未検証** は旧Apple独自Gain Map付きiPhone実写、17,000枚の連続運転、別OSや他社ビューアでの互換性です。保存用途に採用する前に原本を保持したまま、肌色、夜景、空、逆光を含む実写をSDR画面とHDR実機で比較してください。ハイライトの階調、暗部、色相、彩度、向き、撮影情報を確認してください。数値テストだけでは画質を判定できません。
