# QPU-ARK IPコア クライアント統合＆実機自動書き込みガイド

本ドキュメントでは、事前合成済みの暗号化IPコア（`post_synth.dcp`）をお客様のトップレベルデザインへ統合し、**論理合成（Synthesis）から配置配線（Place & Route）、ビットストリーム生成（Bitstream Generation）、さらに実機FPGAボードへの自動書き込み（Hardware Programming）まで**を一括で自動実行する手順を解説します。

---

## 1. 推奨ディレクトリ構成

プロジェクトのルートディレクトリ（例：`client_integration/`）を以下の構成に配置してください。

```text
client_integration/
├── rtl/
│   └── qpu_top_wrapper.v                                   # お客様のトップレベルRTL
├── constraints/
│   └── qpu_top_constraints.xdc                             # ボード固有のピン配置・クロック制約
├── ip_release/
│   ├── post_synth.dcp                                      # QPU-ARK 暗号化済みOOCネットリスト
│   └── qpu_system_amplituhedron_integrated_top_stub.v      # ブラックボックス用スタブファイル
└── run_full_flow.tcl                                       # フルフロー一括自動実行Tclスクリプト
```

---

## 2. 一括実行スクリプト（`run_full_flow.tcl`）の作成

プロジェクトのルートディレクトリに `run_full_flow.tcl` という名前で以下のスクリプトを作成してください。
（※環境に合わせてファイルパスやターゲットデバイス名 `xc7a35tcpg236-1` を適宜変更してください）

```tcl
# ==============================================================================
# QPU-ARK Client-Side Full Flow: Synthesis to Hardware Programming Tcl Script
# Verified Tool: AMD Vivado Design Suite v2026.1
# ==============================================================================

# 1. ターゲットデバイスの設定 (例: Artix-7 Basys 3)
set_part xc7a35tcpg236-1

# 2. 設計ソース（トップRTL・IPスタブ）と制約ファイルの読み込み
read_verilog -sv {./rtl/qpu_top_wrapper.v}
read_verilog {./ip_release/qpu_system_amplituhedron_integrated_top_stub.v}
read_xdc {./constraints/qpu_top_constraints.xdc}

# 3. トップレベルデザインの論理合成 (Synthesis)
puts "INFO: [1/6] Starting Top-Level Synthesis..."
synth_design -top qpu_top_wrapper -part xc7a35tcpg236-1

# 4. 事前合成済み暗号化OOCチェックポイントのリンク
puts "INFO: [2/6] Linking Encrypted OOC IP Checkpoint..."
read_checkpoint -cell {u_qpu_core} {./ip_release/post_synth.dcp}

# 5. 配置 (Place Design)
puts "INFO: [3/6] Starting Place Design..."
place_design

# 6. 配線 (Route Design)
puts "INFO: [4/6] Starting Route Design..."
route_design

# 7. リソース利用率およびタイミングレポートの出力
report_utilization -file "client_integration_utilization.txt"
report_timing_summary -file "client_integration_timing_summary.txt"

# 8. ビットストリーム生成 (.bit)
puts "INFO: [5/6] Generating Bitstream..."
write_bitstream -force "qpu_top_wrapper.bit"

# 9. ハードウェアボードへの自動接続・書き込み
puts "INFO: [6/6] Connecting to Hardware Server and Programming FPGA..."
open_hw_manager
connect_hw_server -url localhost:3121
open_hw_target

# 接続された最初のターゲットデバイスを選択・リフレッシュ
set target_device [lindex [get_hw_devices] 0]
current_hw_device $target_device
refresh_hw_device -update_hw_probes false $target_device

# ビットファイルの割り当てと書き込み実行
set_property PROGRAM.FILE {./qpu_top_wrapper.bit} $target_device
program_hw_devices $target_device
refresh_hw_device $target_device

# ハードウェアサーバーのクローズ
close_hw_target
disconnect_hw_server
close_hw_manager

puts "=============================================================================="
puts "SUCCESS: Full Flow (Synthesis -> Bitstream -> Hardware Programming) Completed!"
puts "=============================================================================="
```

---

## 3. 実行手順

### 事前準備
1. PCと評価用FPGAボード（Artix-7搭載ボード等）をUSBケーブルで接続し、**ボードの電源をON**にしてください。
2. ターミナル（PowerShell または コマンドプロンプト）を開き、Vivadoの環境パスが通っていることを確認してください。

### バッチモードでの一括実行
プロジェクトディレクトリへ移動し、以下のコマンドを1行実行します。VivadoのGUIを開くことなく、バックグラウンドで全工程が自動的に進行します。

```powershell
cd client_integration
vivado -mode batch -source run_full_flow.tcl -log full_flow.log
```

### 完了の確認
* コンソールおよびログファイル（`full_flow.log`）の末尾に `SUCCESS: Full Flow (Synthesis -> Bitstream -> Hardware Programming) Completed!` と表示されれば正常終了です。
* 同時に、FPGAボード上の **DONE LED** が点灯し、実機での動作が開始されます。

---

## 4. トラブルシューティング

| 現象・エラー内容 | 原因と対処法 |
| :--- | :--- |
| **`ERROR: [Labtoolstcl 44-494] There is no active target available`** | FPGAボードの電源が入っていないか、USBケーブルが認識されていません。ケーブルの再接続とデバイスマネージャーでの認識（USB Serial Converter等）を確認してください。 |
| **`CRITICAL WARNING: [Timing 38-282] The design failed to meet the timing requirements`** | トップレベル側で追加したロジックによりタイミング違反が発生しています。出力された `client_integration_timing_summary.txt` を確認し、制約またはパイプライン段数を調整してください。 |
| **ビットストリーム生成のみ行いたい場合** | 実機を接続せずにビルドのみ検証したい場合は、`run_full_flow.tcl` の「`9. ハードウェアボードへの自動接続・書き込み`」以降の行をコメントアウト（行頭に `#` を付与）して実行してください。 |