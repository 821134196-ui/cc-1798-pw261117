# tx_engine — 带取消语义的发送控制 + 深度二命令缓冲

## 功能

发送控制引擎从深度二的命令 FIFO 取命令，把每个包逐拍送到 valid/ready
输出流上。命令格式 `{len[7:0], base[7:0]}`：`len` 为包长（1..255 字），
`base` 为首字数据，包内数据逐拍 +1。

## 取消语义（cancel_i，同步单拍脉冲）

- 发送器已开始输出一包时，cancel **只能丢弃尚未开始的下一包**
  （命令 FIFO 队首），每个脉冲丢一条；
- **已经出过首拍的包必须完整出到包尾**——引擎取走的包不受 cancel 影响；
- cancel 与首拍握手同拍：当前包已提交、照发，cancel 作用于下一包；
- cancel 与链式取新包同拍（上一包末拍握手且队首有命令）：cancel 优先，
  该命令被丢弃而不是被发送。

## 时序特性

- 无停顿时每拍一字；末拍握手时若队首有命令则链式取包，包间零气泡；
- 包尾（及任意拍）被背压时，`tx_valid/tx_data/tx_last` 保持不变；
- `tx_last` 由状态寄存器组合产生，只随有效字出现。

## 目录

```
rtl/tx_cmd_fifo.v   深度二命令缓冲（同步 FIFO）
rtl/tx_engine.v     发送控制引擎（顶层）
tb/tb_tx_engine.v   自校验测试台（T1..T9）
scripts/vcd2ascii.py  VCD → 逐拍 ASCII 波形
Makefile            sim / wave / syn
```

## 运行

```
make sim    # 编译并跑自校验测试台，输出 TESTBENCH PASSED
make wave   # 生成 build/waves.txt 逐拍波形（每拍一行，含事件列）
make syn    # yosys 综合并断言无锁存器
```

## 测试清单

| 用例 | 内容 |
|------|------|
| T1 | 基本多字包，无停顿 |
| T2a | cancel 与首拍握手同拍，队首有下一包 → 当前包发完，下一包丢弃 |
| T2b | cancel 与首拍握手同拍，FIFO 空 → 空操作 |
| T2c | cancel 与首拍握手同拍，当前包仅 1 字（首拍即末拍，链式取包被取消） |
| T3 | 包尾处背压：末字保持，恢复后无缝衔接下一包 |
| T4 | 连续只有一字的包：逐拍末拍，零气泡 |
| T5 | 深度二缓冲：队列满 (B,C) 时一次 cancel 只丢 B，C 存活 |
| T6 | 包中途 cancel 且 FIFO 空 → 空操作 |
| T7 | 无停顿吞吐：首拍到末拍每拍一字（监控逐拍查气泡） |
| T8 | 末拍背压期间 cancel：被压住的末字保持并发完 |
| T9 | 连续两个 cancel 脉冲：排队两包都被丢弃，当前包发完 |

## 验收

- **逐拍波形**：`make wave` 后用 `scripts/vcd2ascii.py --start N --end M`
  查看任意窗口；事件列标注 P(写命令)/C(cancel)/T(取包)/D(丢弃)/B(数据拍)/
  L(末拍)/S(背压保持)。
- **综合无锁存器**：`make syn` 在 `proc` 后执行
  `select -assert-count 0 t:$dlatch t:$adlatch`，并检查 stat 中无
  DLATCH 单元；`check -assert` 保证无多驱动/组合环。
