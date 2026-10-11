/*
 * cva5_debug_subsys -- RISC-V External Debug Support (spec 0.13.2) for CVA5
 * using pulp-platform/riscv-dbg:
 *   dmi_jtag (DTM, BSCANE2 USER3/USER4 variant) -> dm_top (DM) -> SBA -> AXI4-Lite
 *
 * P1: the core is not yet debug-capable, so HART_AVAILABLE=0 marks hart 0
 *     unavailable and debug_req/the slave port are left for P2. What works in
 *     P1: DMI transport, ndmreset (holds the CPU in reset) and System Bus Access.
 *
 * Licensed under the Apache License, Version 2.0.
 */
module cva5_debug_subsys #(
    parameter int unsigned DM_BASE_ADDR   = 32'h5000_0000,
    parameter bit          HART_AVAILABLE = 1'b0
,
    // The main memory window. System bus accesses inside it go straight to
    // the memory's second port; everything else keeps going out over
    // AXI4-Lite, so the debugger can still reach peripherals.
    parameter logic [31:0] RAM_BASE_ADDR = 32'h40000000,
    parameter int unsigned RAM_SIZE_BYTES = 32'd131072) (
    input  logic        clk,
    input  logic        rst_n,          // power-on / board reset, NOT ndmreset

    output logic        ndmreset,       // resets CPU (and optionally peripherals)
    output logic        debug_req,      // to CPU (P2)

    // External JTAG. Unused by the BSCANE2 DTM built for the board, where the
    // TAP comes from the FPGA's own JTAG; the simulation harness compiles
    // riscv-dbg's dmi_jtag_tap instead and drives these.
    input  logic        jtag_tck,
    input  logic        jtag_tms,
    input  logic        jtag_trst_n,
    input  logic        jtag_tdi,
    output logic        jtag_tdo,

    // DM memory slave: debug ROM, program buffer, abstract data (P2)
    input  logic        dm_req,
    input  logic        dm_we,
    input  logic [31:0] dm_addr,
    input  logic [3:0]  dm_be,
    input  logic [31:0] dm_wdata,
    output logic [31:0] dm_rdata,

    // Main memory, port B. Driven directly by the system bus access, which
    // already speaks this shape -- no bus and no arbiter in between.
    output logic        sbamem_req,
    output logic [31:0] sbamem_addr,
    output logic        sbamem_we,
    output logic [3:0]  sbamem_be,
    output logic [31:0] sbamem_wdata,
    input  logic        sbamem_gnt,
    input  logic        sbamem_rvalid,
    input  logic [31:0] sbamem_rdata,

    // System Bus Access, AXI4-Lite master
    output logic [31:0] m_axi_awaddr,
    output logic [2:0]  m_axi_awprot,
    output logic        m_axi_awvalid,
    input  logic        m_axi_awready,
    output logic [31:0] m_axi_wdata,
    output logic [3:0]  m_axi_wstrb,
    output logic        m_axi_wvalid,
    input  logic        m_axi_wready,
    input  logic [1:0]  m_axi_bresp,
    input  logic        m_axi_bvalid,
    output logic        m_axi_bready,
    output logic [31:0] m_axi_araddr,
    output logic [2:0]  m_axi_arprot,
    output logic        m_axi_arvalid,
    input  logic        m_axi_arready,
    input  logic [31:0] m_axi_rdata,
    input  logic [1:0]  m_axi_rresp,
    input  logic        m_axi_rvalid,
    output logic        m_axi_rready
);

    ////////////////////////////////////////////////////
    // DTM: JTAG via the FPGA's own TAP (BSCANE2), CDC'd into clk
    dm::dmi_req_t  dmi_req;
    dm::dmi_resp_t dmi_resp;
    logic dmi_req_valid, dmi_req_ready, dmi_resp_valid, dmi_resp_ready, dmi_rst_n;

    dmi_jtag i_dmi_jtag (
        .clk_i            (clk),
        .rst_ni           (rst_n),
        .testmode_i       (1'b0),
        .dmi_rst_no       (dmi_rst_n),
        .dmi_req_o        (dmi_req),
        .dmi_req_valid_o  (dmi_req_valid),
        .dmi_req_ready_i  (dmi_req_ready),
        .dmi_resp_i       (dmi_resp),
        .dmi_resp_ready_o (dmi_resp_ready),
        .dmi_resp_valid_i (dmi_resp_valid),
        // Ignored by dmi_bscane_tap; used by dmi_jtag_tap in simulation
        .tck_i            (jtag_tck),
        .tms_i            (jtag_tms),
        .trst_ni          (jtag_trst_n),
        .td_i             (jtag_tdi),
        .td_o             (jtag_tdo),
        .tdo_oe_o         ()
    );

    ////////////////////////////////////////////////////
    // Debug Module
    localparam dm::hartinfo_t HARTINFO = '{
        zero1      : '0,
        nscratch   : 4'd2,               // dscratch0/1 (needed for non-zero DM base)
        zero0      : '0,
        dataaccess : 1'b1,
        datasize   : dm::DataCount,
        dataaddr   : dm::DataAddr
    };

    logic        sba_req, sba_we, sba_gnt, sba_rvalid, sba_rerr;
    logic [31:0] sba_addr, sba_wdata, sba_rdata;
    logic [3:0]  sba_be;
    logic        ndmreset_q;

    dm_top #(
        .NrHarts       (1),
        .BusWidth      (32),
        .DmBaseAddress (DM_BASE_ADDR)
    ) i_dm_top (
        .clk_i                (clk),
        .rst_ni               (rst_n),
        .next_dm_addr_i       (32'h0),
        .testmode_i           (1'b0),
        .ndmreset_o           (ndmreset),
        .ndmreset_ack_i       (ndmreset_q & ~ndmreset), // pulse when ndmreset releases
        .dmactive_o           (),
        .debug_req_o          (debug_req),
        .unavailable_i        (~HART_AVAILABLE),
        .hartinfo_i           (HARTINFO),

        .slave_req_i          (dm_req),
        .slave_we_i           (dm_we),
        .slave_addr_i         (dm_addr),
        .slave_be_i           (dm_be),
        .slave_wdata_i        (dm_wdata),
        .slave_rdata_o        (dm_rdata),

        .master_req_o         (sba_req),
        .master_add_o         (sba_addr),
        .master_we_o          (sba_we),
        .master_wdata_o       (sba_wdata),
        .master_be_o          (sba_be),
        .master_gnt_i         (sba_gnt),
        .master_r_valid_i     (sba_rvalid),
        .master_r_err_i       (sba_rerr),
        .master_r_other_err_i (1'b0),
        .master_r_rdata_i     (sba_rdata),

        .dmi_rst_ni           (dmi_rst_n),
        .dmi_req_valid_i      (dmi_req_valid),
        .dmi_req_ready_o      (dmi_req_ready),
        .dmi_req_i            (dmi_req),
        .dmi_resp_valid_o     (dmi_resp_valid),
        .dmi_resp_ready_i     (dmi_resp_ready),
        .dmi_resp_o           (dmi_resp)
    );

    always_ff @(posedge clk) begin
        if (!rst_n) ndmreset_q <= 1'b0;
        else        ndmreset_q <= ndmreset;
    end

    ////////////////////////////////////////////////////
    // System bus access, split by address.
    //
    // Main memory is no longer on a bus -- it is block RAM with a second
    // port -- so RAM traffic goes straight there. Everything else still
    // goes out over AXI4-Lite, which is what keeps the debugger able to
    // read and write peripherals. The split matters because `load` over
    // GDB is almost entirely RAM writes.
    //
    // dm_top issues one access at a time and waits for gnt, so a plain
    // combinational select is sufficient; there is nothing to arbitrate.
    // The decode is a mask compare, so it is only correct while the window is
    // a power of two and the base is aligned to it. Both hold for
    // 0x4000_0000 / 128 KB, but say so at elaboration rather than leave it
    // as a silent assumption -- a misaligned base would send part of the RAM
    // window out onto AXI4-Lite, where nothing answers, and the debugger
    // would hang instead of failing visibly.
    if (RAM_SIZE_BYTES == 0 || (RAM_SIZE_BYTES & (RAM_SIZE_BYTES - 1)) != 0)
        $error("cva5_debug_subsys: RAM_SIZE_BYTES must be a power of two");
    if ((RAM_BASE_ADDR & (RAM_SIZE_BYTES - 1)) != 0)
        $error("cva5_debug_subsys: RAM_BASE_ADDR must be aligned to RAM_SIZE_BYTES");

    logic sba_to_ram;
    assign sba_to_ram =
        (sba_addr & ~(RAM_SIZE_BYTES - 1)) == RAM_BASE_ADDR;

    // Latched for the response, because the memory returns read data a
    // cycle after the request and sba_addr may have moved on by then.
    logic sba_to_ram_q;
    always_ff @(posedge clk) begin
        if (!rst_n)
            sba_to_ram_q <= 1'b0;
        else if (sba_req & sba_gnt)
            sba_to_ram_q <= sba_to_ram;
    end

    assign sbamem_req   = sba_req & sba_to_ram;
    assign sbamem_addr  = sba_addr;
    assign sbamem_we    = sba_we;
    assign sbamem_be    = sba_be;
    assign sbamem_wdata = sba_wdata;

    logic        axil_gnt, axil_rvalid, axil_rerr;
    logic [31:0] axil_rdata;

    dm_sba_axil i_sba_axil (
        .clk       (clk),
        .rst_n     (rst_n),
        .req_i     (sba_req & ~sba_to_ram),
        .addr_i    (sba_addr),
        .we_i      (sba_we),
        .wdata_i   (sba_wdata),
        .be_i      (sba_be),
        .gnt_o     (axil_gnt),
        .r_valid_o (axil_rvalid),
        .r_err_o   (axil_rerr),
        .r_rdata_o (axil_rdata),
        .*
    );

    assign sba_gnt    = sba_to_ram   ? sbamem_gnt    : axil_gnt;
    assign sba_rvalid = sba_to_ram_q ? sbamem_rvalid : axil_rvalid;
    assign sba_rdata  = sba_to_ram_q ? sbamem_rdata  : axil_rdata;
    // Block RAM cannot error; a decode error can only come from the bus.
    assign sba_rerr   = sba_to_ram_q ? 1'b0          : axil_rerr;

endmodule
