IVERILOG ?= iverilog
VVP      ?= vvp
YOSYS    ?= yosys
PYTHON   ?= python3

BUILD := build
RTL   := rtl/tx_engine.v rtl/tx_cmd_fifo.v
TB    := tb/tb_tx_engine.v
VCD   := $(BUILD)/tb_tx_engine.vcd

WAVE_SIGNALS := clk rst_n cmd_valid cmd_ready cmd_len cmd_base cancel take drop \
                cmd_level tx_valid tx_ready tx_data tx_last busy state rem

.PHONY: all sim wave syn clean
all: sim syn

$(BUILD):
	mkdir -p $(BUILD)

# 仿真：自校验测试台，输出 PASS/FAIL 并生成 VCD
sim: | $(BUILD)
	$(IVERILOG) -g2005 -Wall -o $(BUILD)/tb_tx_engine.vvp $(RTL) $(TB)
	$(VVP) $(BUILD)/tb_tx_engine.vvp

# 逐拍波形：从 VCD 渲染 ASCII 波形表
wave: sim
	$(PYTHON) -I scripts/vcd2ascii.py $(VCD) --signals $(WAVE_SIGNALS) > $(BUILD)/waves.txt
	@echo "wrote $(BUILD)/waves.txt"

# 综合检查：必须无锁存器（proc 后断言 0 个 dlatch；stat 中不得出现 DLATCH 单元）
syn: | $(BUILD)
	$(YOSYS) -l $(BUILD)/yosys.log -p \
	  "read_verilog $(RTL); hierarchy -top tx_engine; proc; \
	   select -assert-count 0 t:\$$dlatch t:\$$adlatch; \
	   synth -top tx_engine; check -assert; stat"
	@if grep -qE '\$$_?DLATCH' $(BUILD)/yosys.log; then \
	  echo "SYNTH CHECK FAILED: latch inferred"; exit 1; \
	else \
	  echo "SYNTH CHECK PASSED: no latches"; \
	fi

clean:
	rm -rf $(BUILD)
