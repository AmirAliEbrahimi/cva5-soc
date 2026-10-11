/*
 * Testbench for cva5_mem_bram.
 *
 * Covers the things that cannot be checked by reading the code:
 *   - a read burst starts at the address aligned DOWN to the burst length,
 *     and returns rlen+1 words in ascending order
 *   - a write uses the exact address, NOT the aligned one
 *   - byte enables write only the enabled lanes
 *   - port B (debug SBA) reads and writes, and sees port A's writes
 *   - the two ports work in the same cycle
 *
 * The read/write address distinction is the one that would silently corrupt
 * a cache line, so it is checked with rlen deliberately non-zero on a write.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

module tb_mem_bram;

    localparam int unsigned SIZE_BYTES = 32'd4096;   // small, for simulation
    localparam int unsigned WORDS      = SIZE_BYTES / 4;

    logic clk = 0;
    logic rst = 1;

    int checks = 0;
    int errors = 0;

    mem_interface m();

    logic        sba_req    = 0;
    logic [31:0] sba_addr   = 0;
    logic        sba_we     = 0;
    logic [3:0]  sba_be     = 4'hF;
    logic [31:0] sba_wdata  = 0;
    logic        sba_gnt;
    logic        sba_rvalid;
    logic [31:0] sba_rdata;

    cva5_mem_bram #(.SIZE_BYTES(SIZE_BYTES)) dut (
        .clk(clk), .rst(rst), .mem(m),
        .sba_req(sba_req), .sba_addr(sba_addr), .sba_we(sba_we),
        .sba_be(sba_be), .sba_wdata(sba_wdata),
        .sba_gnt(sba_gnt), .sba_rvalid(sba_rvalid), .sba_rdata(sba_rdata)
    );

    task automatic step();
        clk = 1; #1; clk = 0; #1;
    endtask

    task automatic settle();
        #1;
    endtask

    task automatic check(input string name, input logic ok);
        checks++;
        if (!ok) begin
            errors++;
            $display("FAIL %s", name);
        end
    endtask

    task automatic check_eq32(input string name, input logic [31:0] got,
                              input logic [31:0] exp);
        checks++;
        if (got !== exp) begin
            errors++;
            $display("FAIL %s: got %08x expected %08x", name, got, exp);
        end
    endtask

    // Drive a single-word write and wait for the ack.
    task automatic do_write(input logic [31:2] word_addr,
                            input logic [31:0] data,
                            input logic [3:0]  be,
                            input logic [4:0]  rlen_junk);
        m.request = 1;
        m.rnw     = 0;
        m.addr    = word_addr;
        m.wdata   = data;
        m.wbe     = be;
        // rlen is meaningless for a write; drive something non-zero to prove
        // the DUT does not fold it into the write address.
        m.rlen    = rlen_junk;
        m.id      = 2'b01;
        settle();
        while (!m.ack) step();
        step();
        m.request = 0;
    endtask

    // Drive a read burst and collect rlen+1 words.
    task automatic do_read(input logic [31:2] word_addr,
                           input logic [4:0]  rlen,
                           output logic [31:0] out [32],
                           output int n);
        int got;
        m.request = 1;
        m.rnw     = 1;
        m.addr    = word_addr;
        m.rlen    = rlen;
        m.id      = 2'b10;
        settle();
        while (!m.ack) step();
        step();
        m.request = 0;

        got = 0;
        // Data begins the cycle after the accept and runs back to back.
        for (int c = 0; c < 64 && got <= rlen; c++) begin
            settle();
            if (m.rvalid) begin
                out[got] = m.rdata;
                check($sformatf("rid on beat %0d", got), m.rid == 2'b10);
                got++;
            end
            step();
        end
        n = got;
    endtask

    logic [31:0] burst [32];
    int n;

    initial begin
        m.request = 0;
        m.rnw     = 1;
        m.addr    = '0;
        m.rlen    = '0;
        m.wdata   = '0;
        m.wbe     = '0;
        m.rmw     = 0;
        m.id      = '0;

        repeat (4) step();
        rst = 0;
        repeat (2) step();

        //--------------------------------------------------------------
        // Read latency. The registered read return exists for timing: without
        // it the array's output runs combinationally into the core's fetch
        // path and on to the branch predictor RAM in one cycle, which misses
        // 100 MHz. A pipeline stage is functionally invisible, so pin the
        // latency here or it can be deleted without any check noticing.
        //--------------------------------------------------------------
        do_write(30'h00000008, 32'h5A5A5A5A, 4'hF, 5'd0);
        begin
            int lat;
            m.request = 1;
            m.rnw     = 1;
            m.addr    = 30'h00000008;
            m.rlen    = 5'd0;
            m.id      = 2'b00;
            settle();
            while (!m.ack) step();
            step();                  // the accept cycle completes here
            m.request = 0;
            lat = 0;
            settle();
            while (!m.rvalid && lat < 16) begin
                step();
                settle();
                lat++;
            end
            check("read data is two cycles after the accept", lat == 1);
            check_eq32("latency-check data", m.rdata, 32'h5A5A5A5A);
            step();
        end

        //--------------------------------------------------------------
        // Static outputs
        //--------------------------------------------------------------
        settle();
        check("inv tied low",               m.inv === 1'b0);
        check("write_outstanding tied low", m.write_outstanding === 1'b0);

        //--------------------------------------------------------------
        // Write with a non-zero rlen, then read it back as a single word.
        // If the DUT masks the write address with ~rlen, this lands at the
        // wrong place and the read-back fails.
        //--------------------------------------------------------------
        do_write(30'h000000A3, 32'hDEADBEEF, 4'hF, 5'd3);
        do_read(30'h000000A3, 5'd0, burst, n);
        check("single read returns 1 beat", n == 1);
        check_eq32("write used the exact address, not the aligned one",
                   burst[0], 32'hDEADBEEF);

        //--------------------------------------------------------------
        // Byte enables: only the enabled lanes change.
        //--------------------------------------------------------------
        do_write(30'h00000010, 32'h00000000, 4'hF, 5'd0);
        do_write(30'h00000010, 32'hAABBCCDD, 4'b0101, 5'd0);
        do_read (30'h00000010, 5'd0, burst, n);
        check_eq32("byte enables 0101", burst[0], 32'h00BB00DD);

        do_write(30'h00000011, 32'hFFFFFFFF, 4'hF, 5'd0);
        do_write(30'h00000011, 32'h12345678, 4'b1010, 5'd0);
        do_read (30'h00000011, 5'd0, burst, n);
        check_eq32("byte enables 1010", burst[0], 32'h12FF56FF);

        //--------------------------------------------------------------
        // Read burst alignment. Fill words 0x20..0x23, then request a
        // 4-word burst from 0x22. The burst must start at the aligned base
        // 0x20 and return 0x20,0x21,0x22,0x23 in order.
        //--------------------------------------------------------------
        for (int i = 0; i < 4; i++)
            do_write(30'h00000020 + 30'(i), 32'h1000_0000 + 32'(i), 4'hF, 5'd0);

        do_read(30'h00000022, 5'd3, burst, n);
        check("4-word burst returns 4 beats", n == 4);
        for (int i = 0; i < 4; i++)
            check_eq32($sformatf("burst beat %0d from aligned base", i),
                       burst[i], 32'h1000_0000 + 32'(i));

        //--------------------------------------------------------------
        // A burst already aligned behaves the same way.
        //--------------------------------------------------------------
        do_read(30'h00000020, 5'd3, burst, n);
        check("aligned burst returns 4 beats", n == 4);
        for (int i = 0; i < 4; i++)
            check_eq32($sformatf("aligned beat %0d", i),
                       burst[i], 32'h1000_0000 + 32'(i));

        //--------------------------------------------------------------
        // An 8-word burst from an unaligned address aligns to 8.
        //--------------------------------------------------------------
        for (int i = 0; i < 8; i++)
            do_write(30'h00000040 + 30'(i), 32'h2000_0000 + 32'(i), 4'hF, 5'd0);
        do_read(30'h00000045, 5'd7, burst, n);
        check("8-word burst returns 8 beats", n == 8);
        for (int i = 0; i < 8; i++)
            check_eq32($sformatf("8-burst beat %0d", i),
                       burst[i], 32'h2000_0000 + 32'(i));

        //--------------------------------------------------------------
        // Port B: the debug SBA sees what port A wrote.
        //--------------------------------------------------------------
        sba_addr = 32'h0000_0080;   // word 0x20
        sba_we   = 0;
        sba_req  = 1;
        settle();
        check("sba_gnt immediate", sba_gnt === 1'b1);
        step();
        sba_req = 0;
        settle();
        check("sba_rvalid one cycle later", sba_rvalid === 1'b1);
        check_eq32("sba reads port A's data", sba_rdata, 32'h1000_0000);
        step();

        //--------------------------------------------------------------
        // Port B writes, port A reads it back.
        //
        // The rvalid check is the important one: riscv-dbg's dm_sba leaves
        // WaitWrite only on r_valid (dm_sba.sv:155, 208), so a write that
        // does not return rvalid hangs the debug module. An earlier version
        // of the DUT asserted rvalid for reads only and passed every other
        // check here.
        //--------------------------------------------------------------
        sba_addr  = 32'h0000_0100;  // word 0x40
        sba_we    = 1;
        sba_be    = 4'hF;
        sba_wdata = 32'hCAFEF00D;
        sba_req   = 1;
        settle();
        check("sba_gnt on a write", sba_gnt === 1'b1);
        step();
        sba_req = 0;
        sba_we  = 0;
        settle();
        check("sba_rvalid returns for a WRITE", sba_rvalid === 1'b1);
        step();
        do_read(30'h00000040, 5'd0, burst, n);
        check_eq32("port A reads port B's write", burst[0], 32'hCAFEF00D);

        //--------------------------------------------------------------
        // Port B byte enables.
        //--------------------------------------------------------------
        sba_addr  = 32'h0000_0100;
        sba_we    = 1;
        sba_be    = 4'b0011;
        sba_wdata = 32'h11112222;
        sba_req   = 1;
        step();
        sba_req = 0;
        sba_we  = 0;
        step();
        do_read(30'h00000040, 5'd0, burst, n);
        check_eq32("sba byte enables 0011", burst[0], 32'hCAFE2222);

        //--------------------------------------------------------------
        // Both ports in the same cycle, different addresses.
        //--------------------------------------------------------------
        do_write(30'h00000060, 32'h55555555, 4'hF, 5'd0);
        sba_addr  = 32'h0000_0188;   // word 0x62
        sba_we    = 1;
        sba_be    = 4'hF;
        sba_wdata = 32'h66666666;
        sba_req   = 1;
        m.request = 1;
        m.rnw     = 1;
        m.addr    = 30'h00000060;
        m.rlen    = 5'd0;
        m.id      = 2'b11;
        settle();
        check("port A accepts while port B is active", m.ack === 1'b1);
        step();
        m.request = 0;
        sba_req   = 0;
        sba_we    = 0;
        // Wait for rvalid rather than assuming a latency, so this check does
        // not break the next time a pipeline stage is added or removed.
        begin
            int guard = 0;
            settle();
            while (!m.rvalid && guard < 16) begin
                step();
                settle();
                guard++;
            end
            check("port A read returned during port B write", m.rvalid === 1'b1);
            check_eq32("port A read during port B write", m.rdata, 32'h55555555);
        end
        step();
        do_read(30'h00000062, 5'd0, burst, n);
        check_eq32("port B write landed", burst[0], 32'h66666666);

        //--------------------------------------------------------------
        if (errors == 0)
            $display("PASS tb_mem_bram: %0d checks", checks);
        else
            $display("FAIL tb_mem_bram: %0d of %0d checks failed", errors, checks);
        $finish;
    end

endmodule
