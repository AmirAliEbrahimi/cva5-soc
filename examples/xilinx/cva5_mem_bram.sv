/*
 * cva5_mem_bram -- the SoC's main memory, attached directly to CVA5's native
 * memory interface.
 *
 * Replaces the whole AXI path to memory: axi_adapter inside the wrapper, the
 * AXI interconnect's memory port, axi_bram_ctrl, blk_mem_gen and the register
 * slice in front of them. CVA5 already speaks a plain burst memory protocol
 * on mem_interface; AXI only ever existed because the memory was reached
 * through an interconnect.
 *
 * What that deletes is not just wiring. axi_adapter carries an eight-entry
 * fully-associative outstanding-request tracker with an address hash and
 * byte-granular collision checks (axi_adapter.sv:134-210), and it needs all
 * of it because AXI may return responses out of order, so read/write ordering
 * to the same address has to be rebuilt. Block RAM attached directly cannot
 * reorder anything, so ordering is preserved by construction and none of that
 * machinery is needed. The deleted logic sat inside the wrapper, next to the
 * fetch and branch-predictor logic that forms this design's critical path.
 *
 * Port B is a plain request/grant port for the debug module's system bus
 * access, which already speaks exactly that shape -- dm_top drives
 * req/addr/we/be/wdata and expects gnt and r_valid, which is what
 * dm_sba_axil.sv converted *from* in order to reach AXI. A true-dual-port
 * block RAM gives the debugger its own port with no arbiter and no bus.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

module cva5_mem_bram #(
    // Size of the memory in bytes; must be a power of two. 128 KB is 32
    // RAMB36 on the xc7z020 with byte enables, the same as the IP pair this
    // replaces, and matches RAM_SIZE in examples/sw/soc.h.
    parameter int unsigned SIZE_BYTES = 32'd131072,
    // Optional $readmemh image, one 32-bit word per line. Normally empty:
    // the debugger loads the program over the debug module.
    parameter MEM_FILE = ""
    ) (
        input logic clk,
        input logic rst, //Synchronous, active high -- the core's convention

        // Port A: the CPU's cached memory path (I$ and D$ fills, writebacks)
        mem_interface.mem_slave mem,

        // Port B: the debug module's system bus access
        input  logic        sba_req,
        input  logic [31:0] sba_addr,
        input  logic        sba_we,
        input  logic [3:0]  sba_be,
        input  logic [31:0] sba_wdata,
        output logic        sba_gnt,
        output logic        sba_rvalid,
        output logic [31:0] sba_rdata
    );

    localparam int unsigned WORDS = SIZE_BYTES / 4;
    localparam int unsigned AW    = $clog2(WORDS);   // word-address width

    //------------------------------------------------------------------
    // Port A: CVA5's mem_interface
    //
    // The protocol, as implemented by the two modules that serve it today
    // (apu/busses/axi_adapter.sv and apu/busses/multicore_arbiter.sv):
    //
    //   - the master raises `request` and holds it until `ack`
    //   - `rnw` high is a read of `rlen`+1 consecutive words; `rnw` low is a
    //     SINGLE word write with byte enables (axi_adapter sets awlen to 0)
    //   - read data comes back on `rvalid`/`rdata`/`rid`, and the master
    //     always accepts it: axi_adapter ties AXI rready high, so there is no
    //     backpressure to honour
    //   - `inv`/`inv_addr` broadcast a write to OTHER cores. With one core
    //     multicore_arbiter drives inv only for `i != chosen_port`, which is
    //     never true, so it is tied low here
    //   - `rmw` is only used by atomics, and INCLUDE_AMO is 0 in this build
    //
    // Requests are serialised: nothing new is accepted while a read burst is
    // streaming. That is what preserves read/write ordering to the same
    // address without the collision tracker axi_adapter needs, and it costs
    // nothing, because the master holds `request` until `ack` anyway and a
    // line fill occupies the data phase regardless.
    //------------------------------------------------------------------
    logic            rd_busy;
    logic [AW-1:0]   rd_addr;
    logic [4:0]      rd_left;
    logic [1:0]      rd_id;
    logic            rd_data_valid;

    // Reads and writes do NOT use the same address, and this is easy to get
    // wrong. axi_adapter aligns a read burst's start address DOWN to the
    // burst length (line 81):
    //     axi.araddr = {request_addr[31:7], request_addr[6:2] & ~request_rlen, 2'b00}
    // but leaves a write address untouched (line 113):
    //     axi.awaddr = {request_addr, 2'b00}
    // Masking a read wrongly returns a cache line's words in the wrong
    // order; masking a write wrongly puts the data at the wrong address.
    logic [29:0] rd_base_addr;
    logic [29:0] wr_addr;
    assign rd_base_addr = {mem.addr[31:7], mem.addr[6:2] & ~mem.rlen};
    assign wr_addr      = mem.addr;

    logic accept, accept_rd, accept_wr;
    assign accept    = mem.request & ~rd_busy;
    assign accept_rd = accept &  mem.rnw;
    assign accept_wr = accept & ~mem.rnw;

    assign mem.ack = accept;

    always_ff @(posedge clk) begin
        if (rst) begin
            rd_busy       <= 1'b0;
            rd_data_valid <= 1'b0;
        end else begin
            if (accept_rd) begin
                // rd_data_valid marks that an address is applied to the
                // array this cycle; the data then walks the two pipeline
                // stages below.
                rd_busy       <= (mem.rlen != 0);
                rd_left       <= mem.rlen;
                rd_addr       <= rd_base_addr[AW-1:0] + 1'b1;
                rd_id         <= mem.id;
                rd_data_valid <= 1'b1;
            end else if (rd_busy) begin
                rd_busy       <= (rd_left != 1);
                rd_left       <= rd_left - 1'b1;
                rd_addr       <= rd_addr + 1'b1;
                rd_data_valid <= 1'b1;
            end else begin
                rd_data_valid <= 1'b0;
            end
        end
    end

    // Array address for port A: the accepted request's aligned base on the
    // accepting cycle, the running address during the burst, the write
    // address for a write.
    logic [AW-1:0] a_addr;
    always_comb begin
        if (accept_rd)
            a_addr = rd_base_addr[AW-1:0];   // aligned base
        else if (accept_wr)
            a_addr = wr_addr[AW-1:0];        // exact address
        else
            a_addr = rd_addr;                // running burst address
    end

    logic [31:0] a_rdata;

    //------------------------------------------------------------------
    // Registered read return.
    //
    // This stage is here for timing, and it is not optional. Without it the
    // array's DOADO runs combinationally into the cache's fill-forwarding
    // path and on to the branch predictor's RAM address in one cycle:
    //
    //   main_mem/mem_array_reg/CLKARDCLK -> DOADO           2.454 ns
    //     -> i_cache/idata_bank/a_rdata                     2.028 ns (net)
    //     -> fetch_instruction -> early_branch_flush
    //     -> pc_sel -> bp.next_pc
    //     -> bp_block/addr_table/mem_reg/ADDRARDADDR     total 9.404 ns
    //
    // which missed 100 MHz by 0.143 ns. The AXI path this replaced had four
    // registered stages between the memory and the core; deleting the bus
    // deleted the pipelining with it.
    //
    // The id is pipelined alongside the data rather than held, because a new
    // burst can be accepted while the previous burst's last beats are still
    // draining, and a held id would then be attached to the wrong beat.
    //------------------------------------------------------------------
    // rd_data_valid is already aligned with a_rdata: both are valid the cycle
    // after an address is applied. One more stage on each keeps them
    // together. The id needs two, because it is sampled in the address
    // cycle, one ahead of a_rdata.
    logic        dv_out;
    logic [1:0]  id_arr, id_out;
    logic [31:0] rdata_out;
    logic [1:0]  id_at_addr;

    assign id_at_addr = accept_rd ? mem.id : rd_id;

    always_ff @(posedge clk) begin
        if (rst)
            dv_out <= 1'b0;
        else
            dv_out <= rd_data_valid;

        id_arr    <= id_at_addr;
        id_out    <= id_arr;
        rdata_out <= a_rdata;
    end

    assign mem.rvalid = dv_out;
    assign mem.rdata  = rdata_out;
    assign mem.rid    = id_out;

    // Single-cycle writes, so there is never a write in flight.
    assign mem.write_outstanding = 1'b0;
    // One core: nothing to invalidate.
    assign mem.inv      = 1'b0;
    assign mem.inv_addr = '0;

    //------------------------------------------------------------------
    // Port B: debug module system bus access.
    //
    // Single word accesses, one at a time. Granted immediately, and
    // sba_rvalid pulses one cycle later -- the block RAM's latency.
    //
    // rvalid is asserted for WRITES as well as reads, and that is not
    // optional. riscv-dbg's dm_sba leaves its WaitWrite state only on
    // sbdata_valid_o (dm_sba.sv:155), which is tied straight to
    // master_r_valid_i (line 208), so a write that never returns r_valid
    // hangs the debug module and `load` over GDB stops on its first write.
    // dm_sba_axil, which this replaces, did the same thing by raising
    // r_valid_o on the AXI write response (dm_sba_axil.sv:79).
    //------------------------------------------------------------------
    logic [AW-1:0] b_addr;
    logic [31:0]   b_rdata;

    assign b_addr  = sba_addr[AW+1:2];
    assign sba_gnt = sba_req;

    always_ff @(posedge clk) begin
        if (rst)
            sba_rvalid <= 1'b0;
        else
            sba_rvalid <= sba_req;   // reads AND writes -- see above
    end

    assign sba_rdata = b_rdata;

    //------------------------------------------------------------------
    // The storage: one true-dual-port array with byte enables. Two processes
    // on the same array is the template lowRISC uses for the equivalent
    // memory (prim_generic_ram_2p.sv), and it is what Vivado maps onto
    // RAMB36 in TDP mode. Byte enables force 36-bit primitives, so 128 KB is
    // 32 RAMB36 -- the same count as the axi_bram_ctrl and blk_mem_gen pair
    // this replaces.
    //
    // No ram_style or cascade_height attribute. Measured on the previous
    // attempt, cascade_height only reshaped the fabric output mux, and the
    // pair being replaced here carries no such hint either.
    //------------------------------------------------------------------
    logic [31:0] mem_array [WORDS];

    initial begin
        if (MEM_FILE != "")
            $readmemh(MEM_FILE, mem_array);
    end

    // Port A
    always @(posedge clk) begin
        if (accept_wr) begin
            for (int b = 0; b < 4; b++)
                if (mem.wbe[b])
                    mem_array[a_addr][8*b +: 8] <= mem.wdata[8*b +: 8];
        end
        a_rdata <= mem_array[a_addr];
    end

    // Port B
    always @(posedge clk) begin
        if (sba_req & sba_we) begin
            for (int b = 0; b < 4; b++)
                if (sba_be[b])
                    mem_array[b_addr][8*b +: 8] <= sba_wdata[8*b +: 8];
        end
        b_rdata <= mem_array[b_addr];
    end

endmodule
