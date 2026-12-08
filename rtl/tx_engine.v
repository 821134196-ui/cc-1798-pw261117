`timescale 1ns/1ps
//-----------------------------------------------------------------------------
// tx_engine.v
//
// 发送控制引擎：从深度二的命令 FIFO 取命令，把每个包逐拍送到
// valid/ready 输出流上；无停顿时每拍一字，包间可无缝链接（零气泡）。
//
// 取消语义（cancel_i，同步单拍脉冲）：
//   * 只丢弃“尚未开始的下一包”，即命令 FIFO 队首；每个脉冲丢一条。
//   * 正在发送的包（引擎已取走）绝不受 cancel 影响：
//     已经出过首拍的包必然完整出到包尾。
//   * cancel 与首拍握手同拍：当前包已经提交，必须发完；
//     cancel 作用于排在 FIFO 队首的下一条命令。
//   * cancel 与“链接取新包”同拍（上一包末拍握手且队首有命令）：
//     cancel 优先，该命令被丢弃而不是被发送。
//-----------------------------------------------------------------------------
`default_nettype none

module tx_engine (
    input  wire       clk,
    input  wire       rst_n,

    // 命令输入（主机侧）
    input  wire       cmd_valid_i,
    output wire       cmd_ready_o,
    input  wire [7:0] cmd_len_i,      // 包长 1..255（字）
    input  wire [7:0] cmd_base_i,     // 首字数据

    // 取消：丢弃尚未开始的下一包
    input  wire       cancel_i,

    // 发送流（valid/ready）
    output reg        tx_valid_o,
    input  wire       tx_ready_i,
    output reg  [7:0] tx_data_o,
    output wire       tx_last_o,      // 包尾（末字）

    // 状态
    output wire       busy_o,         // 有包在发
    output wire [1:0] cmd_level_o     // 命令 FIFO 占用
);

    localparam ST_IDLE = 1'b0;
    localparam ST_SEND = 1'b1;

    reg        state;
    reg [7:0]  rem;                   // 当前包尚未被接收的字数（含总线上这拍）

    wire       head_valid;
    wire [7:0] head_len;
    wire [7:0] head_base;
    wire       take;
    wire       drop;

    // 末拍握手：本拍之后当前包结束
    wire       last_beat_hs;
    // 引擎想要队首命令：空闲时，或末拍握手时（链接下一包，零气泡）
    wire       want_head;

    assign last_beat_hs = tx_valid_o & tx_ready_i & tx_last_o;
    assign want_head    = (state == ST_IDLE) | last_beat_hs;

    // cancel 与取包同拍时 cancel 优先：命令被丢弃而不是被发送
    assign take = want_head & head_valid & ~cancel_i;
    assign drop = cancel_i & head_valid;

    tx_cmd_fifo u_cmd_fifo (
        .clk          (clk),
        .rst_n        (rst_n),
        .cmd_valid_i  (cmd_valid_i),
        .cmd_ready_o  (cmd_ready_o),
        .cmd_len_i    (cmd_len_i),
        .cmd_base_i   (cmd_base_i),
        .head_valid_o (head_valid),
        .head_len_o   (head_len),
        .head_base_o  (head_base),
        .take_i       (take),
        .drop_i       (drop),
        .level_o      (cmd_level_o)
    );

    // 末字：剩余计数为 1。valid/data/last 在背压下保持不变。
    assign tx_last_o = (state == ST_SEND) & (rem == 8'd1);
    assign busy_o    = (state == ST_SEND);

    always @(posedge clk) begin
        if (!rst_n) begin
            state      <= ST_IDLE;
            rem        <= 8'd0;
            tx_valid_o <= 1'b0;
            tx_data_o  <= 8'd0;
        end else begin
            case (state)
                ST_IDLE: begin
                    if (take) begin
                        state      <= ST_SEND;
                        rem        <= head_len;
                        tx_data_o  <= head_base;
                        tx_valid_o <= 1'b1;
                    end
                end
                ST_SEND: begin
                    if (tx_valid_o & tx_ready_i) begin
                        if (tx_last_o) begin
                            // 包尾：已出过首拍的包在此完整结束
                            if (take) begin
                                // 链接下一包，tx_valid 保持为 1（零气泡）
                                rem       <= head_len;
                                tx_data_o <= head_base;
                            end else begin
                                state      <= ST_IDLE;
                                tx_valid_o <= 1'b0;
                            end
                        end else begin
                            rem       <= rem - 8'd1;
                            tx_data_o <= tx_data_o + 8'd1;
                        end
                    end
                    // tx_ready_i 为 0 时所有输出保持（背压）
                end
                default: begin
                    state      <= ST_IDLE;
                    tx_valid_o <= 1'b0;
                end
            endcase
        end
    end

endmodule
`default_nettype wire
