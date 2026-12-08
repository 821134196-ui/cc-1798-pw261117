`timescale 1ns/1ps
//-----------------------------------------------------------------------------
// tb_tx_engine.v — tx_engine 自校验测试台
//
// 覆盖：
//   T1  基本多字包，无停顿，逐拍一字
//   T2a cancel 与首拍握手同拍（队首有下一包）→ 当前包发完，下一包被丢弃
//   T2b cancel 与首拍握手同拍（FIFO 空）→ 无效果，当前包发完
//   T2c cancel 与首拍握手同拍（当前包只有 1 字，首拍即末拍）
//   T3  包尾处背压：末字被压住时输出保持，恢复后干净衔接下一包
//   T4  连续只有一字的包：逐拍末拍，零气泡
//   T5  深度二缓冲：当前包在发、队列满(B,C)，一次 cancel 只丢 B，C 存活
//   T6  包中途 cancel 但 FIFO 空 → 纯空操作
//   T7  无停顿吞吐：从首拍到末拍每拍一字（监控逐拍查气泡）
//   T8  末拍背压期间 cancel：被压住的末字必须保持并最终发完
//   T9  连续两个 cancel 脉冲：排队的两包都被丢弃，当前包发完
//
// 校验机制：
//   * 记分牌：逐拍比对 tx_data/tx_last，意外多拍/少拍都会报错
//   * 协议检查：背压期间 tx_valid/tx_data/tx_last 必须保持
//   * T7 吞吐监控：首拍到末拍之间不允许任何气泡
//-----------------------------------------------------------------------------
module tb_tx_engine;

  reg         clk;
  reg         rst_n;
  reg         cmd_valid;
  wire        cmd_ready;
  reg  [7:0]  cmd_len;
  reg  [7:0]  cmd_base;
  reg         cancel;
  wire        tx_valid;
  reg         tx_ready;
  wire [7:0]  tx_data;
  wire        tx_last;
  wire        busy;
  wire [1:0]  cmd_level;

  tx_engine dut (
    .clk         (clk),
    .rst_n       (rst_n),
    .cmd_valid_i (cmd_valid),
    .cmd_ready_o (cmd_ready),
    .cmd_len_i   (cmd_len),
    .cmd_base_i  (cmd_base),
    .cancel_i    (cancel),
    .tx_valid_o  (tx_valid),
    .tx_ready_i  (tx_ready),
    .tx_data_o   (tx_data),
    .tx_last_o   (tx_last),
    .busy_o      (busy),
    .cmd_level_o (cmd_level)
  );

  initial clk = 1'b0;
  always #5 clk = ~clk;

  integer cyc;
  initial cyc = 0;
  always @(posedge clk) cyc = cyc + 1;

  integer errors;

  // ------------------------- 记分牌 -------------------------
  reg [7:0] exp_data [0:4095];
  reg       exp_last [0:4095];
  integer   exp_wr, exp_rd;

  task sb_reset;
    begin
      exp_wr = 0;
      exp_rd = 0;
    end
  endtask

  task sb_expect_packet(input [7:0] base, input [7:0] len);
    integer i;
    begin
      for (i = 0; i < len; i = i + 1) begin
        exp_data[exp_wr] = base + i[7:0];
        exp_last[exp_wr] = (i == len - 1);
        exp_wr = exp_wr + 1;
      end
    end
  endtask

  // 逐拍校验：每个被接收的字必须与记分牌一致
  always @(posedge clk) begin
    if (rst_n && tx_valid && tx_ready) begin
      if (exp_rd == exp_wr) begin
        $display("ERROR @cyc %0d: unexpected beat data=%02x last=%b", cyc, tx_data, tx_last);
        errors = errors + 1;
      end else begin
        if (tx_data !== exp_data[exp_rd]) begin
          $display("ERROR @cyc %0d: data exp=%02x got=%02x", cyc, exp_data[exp_rd], tx_data);
          errors = errors + 1;
        end
        if (tx_last !== exp_last[exp_rd]) begin
          $display("ERROR @cyc %0d: last exp=%b got=%b (data=%02x)", cyc, exp_last[exp_rd], tx_last, tx_data);
          errors = errors + 1;
        end
        exp_rd = exp_rd + 1;
      end
    end
  end

  // 协议检查：被背压时 valid/data/last 必须保持不变
  reg       stalled;
  reg [7:0] held_data;
  reg       held_last;
  always @(posedge clk) begin
    if (!rst_n) begin
      stalled   = 1'b0;
      held_data = 8'd0;
      held_last = 1'b0;
    end else begin
      if (stalled) begin
        if (!tx_valid) begin
          $display("ERROR @cyc %0d: tx_valid dropped during stall", cyc);
          errors = errors + 1;
        end
        if (tx_data !== held_data) begin
          $display("ERROR @cyc %0d: tx_data changed during stall", cyc);
          errors = errors + 1;
        end
        if (tx_last !== held_last) begin
          $display("ERROR @cyc %0d: tx_last changed during stall", cyc);
          errors = errors + 1;
        end
      end
      stalled   = tx_valid && !tx_ready;
      held_data = tx_data;
      held_last = tx_last;
    end
  end

  // FIFO 占用跟踪（证明深度二确实被用到）
  reg [1:0] max_level;
  always @(posedge clk) begin
    if (cmd_level > max_level) max_level = cmd_level;
  end

  // T7 吞吐监控：首拍之后每一拍都必须有字流出，直到收齐 t7_total 个
  reg     t7_arm;
  reg     t7_run;
  integer t7_cycles, t7_beats, t7_total;
  always @(posedge clk) begin
    if (t7_arm) begin
      if (!t7_run) begin
        if (tx_valid && tx_ready) begin
          t7_run    = 1'b1;
          t7_cycles = 1;
          t7_beats  = 1;
        end
      end else begin
        t7_cycles = t7_cycles + 1;
        if (tx_valid && tx_ready) t7_beats = t7_beats + 1;
        if (t7_beats == t7_total) begin
          t7_run = 1'b0;
          t7_arm = 1'b0;
          if (t7_cycles == t7_beats)
            $display("[T7] OK: %0d beats in %0d cycles, one word per beat, no bubbles",
                     t7_beats, t7_cycles);
          else begin
            $display("ERROR [T7]: %0d beats took %0d cycles (bubbles present)",
                     t7_beats, t7_cycles);
            errors = errors + 1;
          end
        end
      end
    end
  end

  // ------------------------- 激励 -------------------------
  task banner(input [8*96:1] s);
    begin
      $display("---- cyc %0d: %0s ----", cyc, s);
    end
  endtask

  // 写一条命令（自动等待 cmd_ready）
  task push_cmd(input [7:0] len, input [7:0] base);
    begin
      cmd_valid = 1'b1;
      cmd_len   = len;
      cmd_base  = base;
      @(posedge clk);
      while (!cmd_ready) @(posedge clk);
      @(negedge clk);
      cmd_valid = 1'b0;
    end
  endtask

  // 等当前包发完、记分牌清空
  task wait_idle;
    begin
      @(negedge clk);
      while (busy || tx_valid || (exp_rd != exp_wr)) @(negedge clk);
      repeat (2) @(negedge clk);
    end
  endtask

  initial begin
    $dumpfile("build/tb_tx_engine.vcd");
    $dumpvars(0, tb_tx_engine);

    errors = 0;
    sb_reset;
    max_level = 2'd0;
    t7_arm = 1'b0; t7_run = 1'b0; t7_cycles = 0; t7_beats = 0; t7_total = 0;
    cmd_valid = 1'b0; cmd_len = 8'd0; cmd_base = 8'd0;
    cancel = 1'b0; tx_ready = 1'b0;
    rst_n = 1'b0;
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ---------------- T1：基本多字包，无停顿 ----------------
    banner("T1: single 5-word packet, no stall");
    sb_expect_packet(8'h40, 8'd5);
    tx_ready = 1'b1;
    push_cmd(8'd5, 8'h40);
    wait_idle;
    sb_reset;

    // ---------------- T2a：cancel 与首拍握手同拍，队首有下一包 ----------------
    banner("T2a: cancel coincident with first-beat handshake (next cmd dropped)");
    sb_expect_packet(8'h10, 8'd4);   // A 必须完整发完
    // B(len=2, base=50) 被丢弃，不进记分牌
    tx_ready = 1'b1;
    fork
      begin
        @(posedge tx_valid);         // A 首字已上总线
        @(negedge clk);              // 对齐：下一拍即首拍握手
        cancel = 1'b1;               // 与首拍握手同拍
        @(negedge clk); cancel = 1'b0;
      end
      begin
        push_cmd(8'd4, 8'h10);       // A
        push_cmd(8'd2, 8'h50);       // B（排队）
      end
    join
    wait_idle;
    sb_reset;

    // ---------------- T2b：cancel 与首拍握手同拍，FIFO 空 ----------------
    banner("T2b: cancel coincident with first-beat handshake (FIFO empty, no-op)");
    sb_expect_packet(8'h20, 8'd3);
    tx_ready = 1'b1;
    fork
      begin
        @(posedge tx_valid);
        @(negedge clk);
        cancel = 1'b1;
        @(negedge clk); cancel = 1'b0;
      end
      begin
        push_cmd(8'd3, 8'h20);
      end
    join
    wait_idle;
    sb_reset;

    // ---------------- T2c：cancel 与首拍握手同拍，当前包只有 1 字 ----------------
    banner("T2c: cancel at first(=last) beat of a 1-word packet (chained start cancelled)");
    sb_expect_packet(8'h30, 8'd1);   // A 的这一个字必须发出去
    // B(len=2, base=60) 被丢弃
    tx_ready = 1'b1;
    fork
      begin
        @(posedge tx_valid);
        @(negedge clk);
        cancel = 1'b1;
        @(negedge clk); cancel = 1'b0;
      end
      begin
        push_cmd(8'd1, 8'h30);       // A，1 字
        push_cmd(8'd2, 8'h60);       // B（排队）
      end
    join
    wait_idle;
    sb_reset;

    // ---------------- T3：包尾处背压 ----------------
    banner("T3: backpressure at packet tail");
    sb_expect_packet(8'h40, 8'd3);   // A
    sb_expect_packet(8'h50, 8'd2);   // B（A 尾拍恢复后无缝衔接）
    tx_ready = 1'b1;
    push_cmd(8'd3, 8'h40);
    push_cmd(8'd2, 8'h50);
    @(posedge tx_last);              // A 末字已上总线
    @(negedge clk); tx_ready = 1'b0; // 在包尾处施加背压
    repeat (3) @(negedge clk);
    tx_ready = 1'b1;
    wait_idle;
    sb_reset;

    // ---------------- T4：连续只有一字的包 ----------------
    banner("T4: three consecutive 1-word packets");
    sb_expect_packet(8'h61, 8'd1);
    sb_expect_packet(8'h62, 8'd1);
    sb_expect_packet(8'h63, 8'd1);
    tx_ready = 1'b1;
    push_cmd(8'd1, 8'h61);
    push_cmd(8'd1, 8'h62);
    push_cmd(8'd1, 8'h63);
    wait_idle;
    sb_reset;

    // ---------------- T5：深度二缓冲，一次 cancel 只丢下一包 ----------------
    banner("T5: depth-2 queue, single cancel drops only the next unstarted packet");
    max_level = 2'd0;
    sb_expect_packet(8'h10, 8'd4);   // A 发完
    // B(len=2, base=22) 被丢弃
    sb_expect_packet(8'h33, 8'd3);   // C 存活，A 之后发出
    tx_ready = 1'b1;
    push_cmd(8'd4, 8'h10);           // A
    push_cmd(8'd2, 8'h22);           // B
    push_cmd(8'd3, 8'h33);           // C（此刻 FIFO 满：B、C）
    cancel = 1'b1;                   // A 发送中途取消一次
    @(negedge clk); cancel = 1'b0;
    wait_idle;
    if (max_level != 2'd2) begin
      $display("ERROR [T5]: command FIFO never reached depth 2 (max=%0d)", max_level);
      errors = errors + 1;
    end
    sb_reset;

    // ---------------- T6：包中途 cancel，FIFO 空 ----------------
    banner("T6: cancel mid-packet with empty FIFO (no-op)");
    sb_expect_packet(8'h70, 8'd4);
    tx_ready = 1'b1;
    push_cmd(8'd4, 8'h70);
    @(posedge tx_valid);
    @(negedge clk);
    @(negedge clk); cancel = 1'b1;   // 首拍已过之后取消
    @(negedge clk); cancel = 1'b0;
    wait_idle;
    sb_reset;

    // ---------------- T7：无停顿吞吐，每拍一字 ----------------
    banner("T7: no-stall throughput, one word per beat across packets");
    sb_expect_packet(8'h01, 8'd3);
    sb_expect_packet(8'h11, 8'd1);
    sb_expect_packet(8'h21, 8'd4);
    sb_expect_packet(8'h31, 8'd2);
    sb_expect_packet(8'h41, 8'd1);
    t7_total = 11;
    t7_arm   = 1'b1;
    tx_ready = 1'b1;
    push_cmd(8'd3, 8'h01);
    push_cmd(8'd1, 8'h11);
    push_cmd(8'd4, 8'h21);
    push_cmd(8'd2, 8'h31);
    push_cmd(8'd1, 8'h41);
    wait_idle;
    if (t7_arm || t7_run) begin
      $display("ERROR [T7]: throughput monitor did not see all %0d beats", t7_total);
      errors = errors + 1;
    end
    sb_reset;

    // ---------------- T8：末拍背压期间 cancel ----------------
    banner("T8: cancel while the last word is backpressured");
    sb_expect_packet(8'h50, 8'd3);   // A 必须完整发完
    // B(len=2, base=60) 在 A 尾拍被压住期间被丢弃
    tx_ready = 1'b1;
    push_cmd(8'd3, 8'h50);
    push_cmd(8'd2, 8'h60);
    @(posedge tx_last);
    @(negedge clk); tx_ready = 1'b0; // 压住 A 的末字
    @(negedge clk);
    cancel = 1'b1;                   // 背压期间取消：只丢 B，A 的末字必须保持
    @(negedge clk); cancel = 1'b0;
    repeat (2) @(negedge clk);
    tx_ready = 1'b1;
    wait_idle;
    sb_reset;

    // ---------------- T9：连续两个 cancel 脉冲 ----------------
    banner("T9: two cancel pulses drain both queued packets");
    sb_expect_packet(8'h5A, 8'd3);   // A 发完
    // B(len=1, base=6B)、C(len=1, base=7C) 都被丢弃
    tx_ready = 1'b1;
    fork
      begin
        @(posedge tx_valid);
        @(negedge clk);
        @(negedge clk); cancel = 1'b1;   // 两个节拍宽的 cancel：每拍丢一条
        @(negedge clk);
        @(negedge clk); cancel = 1'b0;
      end
      begin
        push_cmd(8'd3, 8'h5A);
        push_cmd(8'd1, 8'h6B);
        push_cmd(8'd1, 8'h7C);
      end
    join
    wait_idle;
    sb_reset;

    // ---------------- 汇总 ----------------
    banner("all tests done");
    if (errors == 0) $display("TESTBENCH PASSED");
    else             $display("TESTBENCH FAILED: %0d error(s)", errors);
    $finish;
  end

  // 全局看门狗
  initial begin
    #200000;
    $display("ERROR: global timeout");
    $finish;
  end

endmodule
