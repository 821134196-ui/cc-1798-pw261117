`timescale 1ns/1ps
//-----------------------------------------------------------------------------
// tx_cmd_fifo.v
//
// 深度二的命令缓冲（同步 FIFO，DEPTH=2）。
//
// 一条命令 = {len[7:0], base[7:0]}：
//   len  : 包长（字数），合法范围 1..255
//   base : 包首字数据（发送引擎逐拍 +1 生成后续数据）
//
// 队首命令永远是“尚未开始”的包：发送引擎用 take_i 取走它开始发送，
// 取消逻辑用 drop_i 丢弃它。两者都使队首弹出；同一拍允许 push + pop。
//-----------------------------------------------------------------------------
`default_nettype none

module tx_cmd_fifo (
    input  wire        clk,
    input  wire        rst_n,

    // 主机写命令
    input  wire        cmd_valid_i,
    output wire        cmd_ready_o,
    input  wire [7:0]  cmd_len_i,
    input  wire [7:0]  cmd_base_i,

    // 发送引擎读队首（组合可见）
    output wire        head_valid_o,
    output wire [7:0]  head_len_o,
    output wire [7:0]  head_base_o,
    input  wire        take_i,        // 引擎取走队首（开始发送）
    input  wire        drop_i,        // 取消丢弃队首（未开始的包）

    output wire [1:0]  level_o        // 当前占用 0..2
);

    reg  [15:0] mem [0:1];            // {len, base}
    reg         wr_ptr;
    reg         rd_ptr;
    reg  [1:0]  count;

    wire        pop;
    wire        push;
    wire [15:0] head_cmd;

    assign pop          = (take_i | drop_i) & (count != 2'd0);
    assign push         = cmd_valid_i & cmd_ready_o;

    // 满（count==2）且同拍有弹出时，仍可接收一条新命令
    assign cmd_ready_o  = (count < 2'd2) | pop;

    assign head_valid_o = (count != 2'd0);
    assign head_cmd     = mem[rd_ptr];
    assign head_len_o   = head_cmd[15:8];
    assign head_base_o  = head_cmd[7:0];
    assign level_o      = count;

    always @(posedge clk) begin
        if (!rst_n) begin
            wr_ptr <= 1'b0;
            rd_ptr <= 1'b0;
            count  <= 2'd0;
            mem[0] <= 16'd0;
            mem[1] <= 16'd0;
        end else begin
            if (push) begin
                mem[wr_ptr] <= {cmd_len_i, cmd_base_i};
                wr_ptr      <= ~wr_ptr;
            end
            if (pop) begin
                rd_ptr <= ~rd_ptr;
            end
            count <= count + {1'b0, push} - {1'b0, pop};
        end
    end

endmodule
`default_nettype wire
