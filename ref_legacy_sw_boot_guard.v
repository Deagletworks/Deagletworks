// =============================================================================
// Company: Deagletworks / Crystal ARK
// Engineer: Akima Isao
// File Name: ref_legacy_sw_boot_guard.v
// Description: Legacy Software-Simulated Boot Guard (Sequential Fetch -> Gap -> Verify)
//              Demonstrates TOCTOU vulnerability window & higher latency vs HW Guard
// Target: Xilinx/AMD 7-Series / UltraScale+ FPGA (Vivado v2026.1 compatible)
// =============================================================================

module ref_legacy_sw_boot_guard #(
    parameter integer ADDR_WIDTH        = 32,
    parameter integer DATA_WIDTH        = 32,
    parameter integer IMAGE_SIZE_WORDS  = 1024, // 4KB ブートイメージ
    parameter integer TOCTOU_GAP_CYCLES = 64,   // CheckとUseの間（SW切り替え遅延・TOCTOU窓）
    parameter integer SW_CYCLES_PER_WORD = 8    // CPUソフトウェアハッシュ演算の1ワードあたりサイクル数
)(
    input  wire                      clk,
    input  wire                      rst_n,
    input  wire                      boot_start,
    
    // 外部フラッシュ（SPI Flash / ROM）読み出しインタフェース
    output reg                       flash_rd_en,
    output reg  [ADDR_WIDTH-1:0]     flash_addr,
    input  wire [DATA_WIDTH-1:0]     flash_rdata,
    input  wire                      flash_rvalid,
    
    // 共有/外部SRAM（実行用バッファ）インタフェース
    output reg                       sram_wr_en,
    output reg  [ADDR_WIDTH-1:0]     sram_addr,
    output reg  [DATA_WIDTH-1:0]     sram_wdata,
    
    // 攻撃シミュレーション用: 共有SRAMへの外部バス改ざんポート（TOCTOU攻撃インジェクション）
    input  wire                      tamper_we,
    input  wire [9:0]                tamper_word_idx,
    input  wire [DATA_WIDTH-1:0]     tamper_wdata,
    
    // 期待値ルートハッシュ (SHA-256: 256bit)
    input  wire [255:0]              golden_root_hash,
    
    // システム出力制御およびベンチマーク計測用信号
    output reg                       boot_ready,
    output reg                       security_violation,
    output wire                      toctou_window_active, // 改ざん可能な時間窓の可視化フラグ
    output reg  [3:0]                fsm_state_out,
    output reg  [31:0]               total_latency_cycles
);

    // FSM ステート定義
    localparam [3:0] ST_IDLE          = 4'h0,
                     ST_DMA_FETCH     = 4'h1, // 1. フラッシュからSRAMへ全コピー（ハッシュ未計算）
                     ST_WAIT_RVALID   = 4'h2,
                     ST_TOCTOU_WINDOW = 4'h3, // 2. コピー完了〜SW検証開始までの脆弱性ウィンドウ
                     ST_SW_HASH_LOOP  = 4'h4, // 3. CPUがSRAMから再読出ししてソフトウェアハッシュ計算
                     ST_COMPARE       = 4'h5, // 4. ハッシュ比較
                     ST_BOOT_RELEASE  = 4'h6, // 5. CPUジャンプ（実行開始）
                     ST_ERROR_LOCK    = 4'h7;

    reg [3:0]  state, next_state;
    reg [15:0] word_counter;
    reg [15:0] gap_counter;
    reg [7:0]  sw_step_counter;
    reg        counting_active;

    // 共有SRAMバッファ（FPGA BRAM推論用: 1024ワード）
    reg [DATA_WIDTH-1:0] shared_sram [0:1023];
    reg [255:0]          sw_rolling_hash;

    assign fsm_state_out        = state;
    assign toctou_window_active = (state == ST_TOCTOU_WINDOW) || (state == ST_BOOT_RELEASE);

    // -------------------------------------------------------------------------
    // 1. FSM 状態遷移ロジック
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= ST_IDLE;
        end else begin
            state <= next_state;
        end
    end

    // -------------------------------------------------------------------------
    // 2. 次状態制御
    // -------------------------------------------------------------------------
    always @(*) begin
        next_state  = state;
        flash_rd_en = 1'b0;
        sram_wr_en  = 1'b0;

        case (state)
            ST_IDLE: begin
                if (boot_start) begin
                    next_state = ST_DMA_FETCH;
                end
            end

            ST_DMA_FETCH: begin
                if (word_counter < IMAGE_SIZE_WORDS) begin
                    flash_rd_en = 1'b1;
                    next_state  = ST_WAIT_RVALID;
                end else begin
                    // 全コピー完了後、ソフトウェア検証起動までのタイムラグ（TOCTOU窓）へ遷移
                    next_state  = ST_TOCTOU_WINDOW;
                end
            end

            ST_WAIT_RVALID: begin
                if (flash_rvalid) begin
                    sram_wr_en = 1'b1; // ハッシュ計算せずそのままSRAMへ書込
                    next_state = ST_DMA_FETCH;
                end
            end

            ST_TOCTOU_WINDOW: begin
                if (gap_counter >= TOCTOU_GAP_CYCLES - 1) begin
                    next_state = ST_SW_HASH_LOOP;
                end
            end

            ST_SW_HASH_LOOP: begin
                if ((word_counter >= IMAGE_SIZE_WORDS - 1) && (sw_step_counter >= SW_CYCLES_PER_WORD - 1)) begin
                    next_state = ST_COMPARE;
                end
            end

            ST_COMPARE: begin
                if (sw_rolling_hash == golden_root_hash) begin
                    next_state = ST_BOOT_RELEASE;
                end else begin
                    next_state = ST_ERROR_LOCK;
                end
            end

            ST_BOOT_RELEASE: begin
                next_state = ST_BOOT_RELEASE;
            end

            ST_ERROR_LOCK: begin
                next_state = ST_ERROR_LOCK;
            end

            default: begin
                next_state = ST_IDLE;
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // 3. データパス・共有SRAM管理（TOCTOU攻撃による外部書き換えを許容）
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            word_counter         <= 16'h0;
            gap_counter          <= 16'h0;
            sw_step_counter      <= 8'h0;
            flash_addr           <= {ADDR_WIDTH{1'b0}};
            sram_addr            <= {ADDR_WIDTH{1'b0}};
            sram_wdata           <= {DATA_WIDTH{1'b0}};
            boot_ready           <= 1'b0;
            security_violation   <=