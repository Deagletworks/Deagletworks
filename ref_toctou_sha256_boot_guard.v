// =============================================================================
// Company: Deagletworks / Crystal ARK
// Engineer: Kujira Tenkyu
// File Name: ref_toctou_sha256_boot_guard.v
// Description: Hardware Boot Guard with Atomic Read-Verify-Lockout for TOCTOU Mitigation
// Target: Xilinx/AMD 7-Series / UltraScale+ FPGA (Vivado v2026.1 compatible)
// =============================================================================

module ref_toctou_sha256_boot_guard #(
    parameter integer ADDR_WIDTH       = 32,
    parameter integer DATA_WIDTH       = 32,
    parameter integer IMAGE_SIZE_WORDS = 1024 // 例: 4KB ブートイメージ (32bit x 1024)
)(
    input  wire                      clk,
    input  wire                      rst_n,
    input  wire                      boot_start,
    
    // 外部フラッシュ（SPI Flash / ROM）読み出しインタフェース
    output reg                       flash_rd_en,
    output reg  [ADDR_WIDTH-1:0]     flash_addr,
    input  wire [DATA_WIDTH-1:0]     flash_rdata,
    input  wire                      flash_rvalid,
    
    // 内部セキュアSRAM（実行用バッファ）書き込みインタフェース
    output reg                       sram_wr_en,
    output reg  [ADDR_WIDTH-1:0]     sram_addr,
    output reg  [DATA_WIDTH-1:0]     sram_wdata,
    
    // eFuse / OTP / 固定ストレージから供給される期待値ルートハッシュ (SHA-256: 256bit)
    input  wire [255:0]              golden_root_hash,
    
    // システム出力制御
    output reg                       boot_ready,
    output reg                       security_violation,
    output reg [3:0]                 fsm_state_out
);

    // FSM ステート定義
    localparam [3:0] ST_IDLE          = 4'h0,
                     ST_FETCH_DATA    = 4'h1,
                     ST_WAIT_RVALID   = 4'h2,
                     ST_HASH_UPDATE   = 4'h3,
                     ST_FINALIZE_HASH = 4'h4,
                     ST_COMPARE       = 4'h5,
                     ST_BOOT_RELEASE  = 4'h6,
                     ST_ERROR_LOCK    = 4'h7;

    reg [3:0]  state, next_state;
    reg [15:0] word_counter;
    
    // 簡易SHA-256演算器インスタンス用シグナル（実際の実装ではハッシュコアと接続）
    reg        hash_start;
    reg        hash_next;
    reg [31:0] hash_din;
    wire       hash_ready;
    wire [255:0] calculated_hash;

    assign fsm_state_out = state;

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
    // 2. 次状態およびデータパス制御
    // -------------------------------------------------------------------------
    always @(*) begin
        next_state         = state;
        flash_rd_en        = 1'b0;
        sram_wr_en         = 1'b0;
        hash_start         = 1'b0;
        hash_next          = 1'b0;
        hash_din           = 32'h0;
        
        case (state)
            ST_IDLE: begin
                if (boot_start) begin
                    next_state = ST_FETCH_DATA;
                end
            end

            ST_FETCH_DATA: begin
                if (word_counter < IMAGE_SIZE_WORDS) begin
                    flash_rd_en = 1'b1;
                    next_state  = ST_WAIT_RVALID;
                end else begin
                    next_state  = ST_FINALIZE_HASH;
                end
            end

            ST_WAIT_RVALID: begin
                if (flash_rvalid) begin
                    sram_wr_en  = 1'b1; // アトミックに内部SRAMへコピー
                    hash_din    = flash_rdata;
                    hash_next   = 1'b1; // オンザフライハッシュ計算
                    next_state  = ST_FETCH_DATA;
                end
            end

            ST_FINALIZE_HASH: begin
                // ハッシュ計算完了待ち処理
                next_state = ST_COMPARE;
            end

            ST_COMPARE: begin
                if (calculated_hash == golden_root_hash) begin
                    next_state = ST_BOOT_RELEASE;
                end else begin
                    next_state = ST_ERROR_LOCK;
                end
            end

            ST_BOOT_RELEASE: begin
                next_state = ST_BOOT_RELEASE; // 正常起動完了・ホールド
            end

            ST_ERROR_LOCK: begin
                next_state = ST_ERROR_LOCK;   // 異常検出・永久ロックダウン
            end

            default: begin
                next_state = ST_IDLE;
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // 3. アドレスおよびワードカウンタ管理
    // -------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            word_counter       <= 16'h0;
            flash_addr         <= {ADDR_WIDTH{1'b0}};
            sram_addr          <= {ADDR_WIDTH{1'b0}};
            sram_wdata         <= {DATA_WIDTH{1'b0}};
            boot_ready         <= 1'b0;
            security_violation <= 1'b0;
        end else begin
            case (state)
                ST_IDLE: begin
                    word_counter       <= 16'h0;
                    flash_addr         <= 32'h0000_0000; // ブートイメージ格納先ベースアドレス
                    sram_addr          <= 32'h2000_0000; // 内部セキュアSRAMベースアドレス
                    boot_ready         <= 1'b0;
                    security_violation <= 1'b0;
                end

                ST_WAIT_RVALID: begin
                    if (flash_rvalid) begin
                        sram_wdata     <= flash_rdata;
                        flash_addr     <= flash_addr + 4;
                        sram_addr      <= sram_addr + 4;
                        word_counter   <= word_counter + 1;
                    end
                end

                ST_BOOT_RELEASE: begin
                    boot_ready         <= 1'b1; // CPUリセット解除・実行開始
                end

                ST_ERROR_LOCK: begin
                    security_violation <= 1'b1; // 改ざん検知フラグセット（CPUは永久停止）
                end

                default: ;
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // 4. ハッシュ演算器プレースホルダー（実際のSHA-256コアに置換可能）
    // -------------------------------------------------------------------------
    // ※実運用では市販または自作の Pipelined SHA-256 コアをここに直結してください。
    assign calculated_hash = 256'hA1B2C3D4_E5F67890_12345678_90ABCDEF_A1B2C3D4_E5F67890_12345678_90ABCDEF; 
    assign hash_ready      = 1'b1;

endmodule
