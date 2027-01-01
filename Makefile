# RV64 cores - test entry points
#
#   make            all tests (unit + core + both compliance suites)
#   make unit       module-level cocotb tests
#   make core       hazard/random/timing tests vs reference ISS
#   make riscv-tests / make arch-test
#   make bench      C benchmarks: checksums vs ISS, cycles / IPC per kernel
#   make mutation   prove the tests catch injected pipeline bugs
#   make lint       Verilator -Wall lint
#   make synth      FPGA resources and clock estimate, both cores (fpga/synth.py)
#   make linux      build Linux, firmware and a root file system (linux/README.md)
#   make linux-boot boot it on CORE
#   make ubuntu     Ubuntu 24.04 instead of BusyBox; make ubuntu-boot
#
# Options:  CORE=inorder|ooo   SIM=verilator|icarus   JOBS=N   WAVES=1   N_RANDOM=100
#           N_RANDOM_IRQ=50   MEM_MAXLAT=15 (random memory latency, default 6)
#           FPU=0 (cores without F and D)   L2_KB=256 (second-level cache, also for linux-boot)

SIM      ?= verilator
JOBS     ?= $(shell nproc 2>/dev/null || echo 2)
PYTEST   ?= python3 -m pytest
PYTEST_ARGS = -q $(if $(filter-out 1,$(JOBS)),-n $(JOBS))

CORE     ?= inorder
export SIM CORE

RTL = rtl/rv64_pkg.sv rtl/rv64_alu.sv rtl/rv64_regfile.sv rtl/rv64_imm_gen.sv \
      rtl/rv64_decoder.sv rtl/rv64_branch_unit.sv rtl/rv64_forward_unit.sv \
      rtl/rv64_lsu.sv rtl/rv64_ldfmt.sv rtl/rv64_mul.sv rtl/rv64_div.sv rtl/rv64_csr.sv rtl/rv64_bpu.sv \
      rtl/rv64_rvc_expand.sv rtl/rv64_plru.sv rtl/rv64_icache.sv rtl/rv64_dcache.sv rtl/rv64_dpf.sv rtl/rv64_dmem.sv \
      rtl/rv64_tlb.sv rtl/rv64_itlb2.sv rtl/rv64_pte_perm.sv rtl/rv64_ptw.sv rtl/rv64_fetch.sv rtl/rv64_biu.sv \
      rtl/rv64_fpu_pkg.sv rtl/rv64_fpu_unpack.sv rtl/rv64_fpu_round.sv rtl/rv64_fpu.sv \
      rtl/rv64_fdivsqrt.sv rtl/rv64_fpipe.sv \
      rtl/rv64_ooo_table.sv rtl/rv64_ooo_rename.sv rtl/rv64_ooo_prf.sv rtl/rv64_ooo_iq.sv rtl/rv64_ooo_lsu.sv \
      rtl/rv64_ooo_core.sv \
      rtl/rv64_core.sv rtl/rv64_clint.sv rtl/rv64_axi_regs.sv rtl/rv64_axi_xbar.sv rtl/rv64_uart.sv rtl/rv64_plic.sv \
      rtl/rv64_axi_merge.sv rtl/rv64_l2.sv rtl/rv64_hub.sv rtl/rv64_hub_port.sv \
      rtl/rv64_axi_check.sv rtl/rv64_axi_mem_sim.sv rtl/rv64_axi_copy.sv rtl/rv64_soc.sv

# The RFSoC 4x2 (docs/board.md): the synthesizable part, and the simulation top around it
BOARD_RTL = $(filter-out rtl/rv64_axi_check.sv rtl/rv64_axi_mem_sim.sv rtl/rv64_axi_copy.sv rtl/rv64_soc.sv,$(RTL)) \
            rtl/rv64_axi_split.sv rtl/rv64_axi_halt.sv rtl/rv64_virtio_regs.sv rtl/rv64_board_ctl.sv rtl/rv64_board_top.sv
BOARD_SIM = $(BOARD_RTL) rtl/rv64_axi_check.sv rtl/rv64_axi_slave_check.sv rtl/rv64_axi_mem_sim.sv rtl/rv64_board_sim.sv

FPGA_RTL = $(filter-out rtl/rv64_axi_merge.sv rtl/rv64_axi_check.sv rtl/rv64_axi_mem_sim.sv rtl/rv64_axi_copy.sv rtl/rv64_soc.sv,$(RTL)) \
           fpga/rv64_axi_bram.sv fpga/rv64_fpga_top.sv

.PHONY: all test unit core compliance riscv-tests arch-test bench mutation lint synth suites clean \
        linux linux-boot ubuntu ubuntu-boot board-linux board-boot board-files print-rtl print-board

all: test

test: suites
	$(PYTEST) $(PYTEST_ARGS) tests

unit:
	$(PYTEST) $(PYTEST_ARGS) tests/unit

core:
	$(PYTEST) $(PYTEST_ARGS) tests/core

compliance: suites
	$(PYTEST) $(PYTEST_ARGS) tests/compliance

riscv-tests: suites
	$(PYTEST) $(PYTEST_ARGS) tests/compliance/test_riscv_tests.py

arch-test: suites
	$(PYTEST) $(PYTEST_ARGS) tests/compliance/test_arch_test.py

bench:
	$(PYTEST) -q -s tests/bench

mutation: suites
	python3 scripts/mutation_check.py -n $(JOBS)

lint:
	verilator --lint-only -Wall --top-module rv64_soc $(RTL)
	verilator --lint-only -Wall --top-module rv64_soc -GOOO=1 $(RTL)
	verilator --lint-only -Wall --top-module rv64_soc -GL2_KB=256 $(RTL)
	verilator --lint-only -Wall --top-module rv64_soc -GL2_KB=4 -GL2_WAYS=8 -GL2_PF=0 -GL2_URAM=1 $(RTL)
	for ooo in 0 1; do for fpu in 0 1; do \
	    verilator --lint-only -Wall --top-module rv64_fpga_top -GOOO=$$ooo -GFPU=$$fpu $(FPGA_RTL) || exit 1; done; done
	verilator --lint-only -Wall --top-module rv64_fpga_top -GL2_KB=256 $(FPGA_RTL)
	verilator --lint-only -Wall --top-module rv64_board_sim $(BOARD_SIM)
	verilator --lint-only -Wall --top-module rv64_board_sim -GOOO=0 $(BOARD_SIM)
	verilator --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-WIDTHTRUNC --top-module rv64_board $(BOARD_RTL) fpga/rfsoc4x2/rv64_board.v

synth:
	python3 fpga/synth.py

suites: third_party/riscv-tests/isa third_party/riscv-arch-test/riscv-test-suite

third_party/riscv-tests/isa third_party/riscv-arch-test/riscv-test-suite:
	./scripts/fetch_suites.sh

clean:
	rm -rf build .pytest_cache tests/**/__pycache__ results.xml

linux:
	JOBS=$(JOBS) linux/build.sh

LINUX_BUILD ?= build/linux
linux-boot:
	test -e $(LINUX_BUILD)/image.hex || $(MAKE) linux
	linux/sim.sh $(CORE) > $(LINUX_BUILD)/sim_$(CORE).log
	$(LINUX_BUILD)/sim_$(CORE)/Vrv64_soc +hex=$(LINUX_BUILD)/image.hex \
	    +type='cat /proc/cpuinfo\nps\nmd5sum /bin/busybox\npoweroff -f\n'

ubuntu:
	JOBS=$(JOBS) linux/ubuntu.sh

ubuntu-boot:
	test -e $(LINUX_BUILD)/ubuntu/image.hex || $(MAKE) ubuntu
	RAM_ADDR_WIDTH=26 LINUX_BUILD=$(LINUX_BUILD)/ubuntu linux/sim.sh $(CORE) > $(LINUX_BUILD)/ubuntu/sim_$(CORE).log
	$(LINUX_BUILD)/ubuntu/sim_$(CORE)/Vrv64_soc +hex=$(LINUX_BUILD)/ubuntu/image.hex \
	    +type='cat /etc/os-release\ndpkg -l | grep -c ^ii\nperl -e "print 4*atan2(1,1), chr(10)"\n'\
	'perl -e "syscall(142, 0xfee1dead, 672274793, 0x4321fedc, 0)"\n'

# The RFSoC 4x2 (docs/board.md, fpga/rfsoc4x2/README.md): images, and a boot of them in simulation (half an hour or so)
board-linux:
	JOBS=$(JOBS) linux/board.sh

board-boot:
	test -e $(LINUX_BUILD)/board/Image || $(MAKE) board-linux
	linux/board_sim.sh $(CORE) > $(LINUX_BUILD)/board_sim_$(CORE).log
	cp $(LINUX_BUILD)/board/disk.img $(LINUX_BUILD)/board/scratch_$(CORE).img
	$(LINUX_BUILD)/board_$(CORE)/Vrv64_board_sim boot --dir $(LINUX_BUILD)/board --disk $(LINUX_BUILD)/board/scratch_$(CORE).img \
	    --mem 128 --net sim +mem_minlat=25 +type='ifconfig eth0 10.0.0.2 up; ping -c 1 10.0.0.1\nmd5sum /bin/busybox\npoweroff -f\n'

# Everything the board needs besides the bitstream, in one file
board-files:
	test -e $(LINUX_BUILD)/board/Image || $(MAKE) board-linux
	rm -rf build/rv64board && mkdir -p build/rv64board
	cd $(LINUX_BUILD)/board && cp firmware.bin Image board.dtb disk.img $(CURDIR)/build/rv64board/
	cd fpga/rfsoc4x2/host && cp Makefile rv64host.c platform_arm.c platform.h programs.h load.py net.sh $(CURDIR)/build/rv64board/
	tar -C build -czf build/rv64board.tar.gz rv64board && ls -l build/rv64board.tar.gz

print-rtl:
	@echo $(RTL)

print-board:
	@echo $(BOARD_SIM)
