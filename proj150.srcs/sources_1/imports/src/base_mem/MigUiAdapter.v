//=============================================================================
// Module: MigUiAdapter
// Purpose: Connects the CS150 clock-crossing FIFOs (mig_caf / mig_wdf / mig_rdf) to the
//          MIG 7-series NATIVE user interface, configured 4:1 / BL8 / x16 DDR3L, i.e. ONE
//          128-bit beat per command (the configuration proven on hardware by arty-mig-test).
//          Entirely in the clk_mig_ui (ui_clk, 81.25 MHz) domain. Replaces MIGAdapter.v
//          (written for the 2:1 / 64-bit UI).
//
// Contract kept from the old DDR2 design (so Cache/RequestController/GPU are unchanged):
//   * One mig_caf entry {cmd[2:0], addr[27:0]} = one 256-bit access = TWO 128-bit beats:
//     a MIG command at addr and one at addr+8 (app_addr is in 16-bit units, 8 units = 16 B).
//   * A write consumes TWO mig_wdf entries {mask[15:0], data[127:0]}, first one for addr,
//     second for addr+8. mask bit 1 = byte NOT written (MIG convention; Cache.v inverts).
//   * A read produces TWO mig_rdf entries, in order (the native UI returns reads in order).
//   * addr[27] is the MIG rank bit and must be 0 (byte address >> 1 gives 27 bits for 256 MB).
//
// Read credits: MIG read data can NOT be back-pressured. The old adapter wrote mig_rdf without
//   checking it, so when PixelFeeder flooded the memory with reads the FIFO overflowed, beats
//   were lost, and RequestController (which matches data to requesters by counting) handed every
//   later read to the wrong client. Here a read command is only issued while
//      (beats in flight) < MAX_INFLIGHT  AND  mig_rdf prog_full is low,
//   with prog_full set (ip/mig_rdf.tcl) far enough below the depth that every beat in
//   flight always has room. CREDIT_EN=0 restores the old unthrottled behavior (sim only).
// rdf_overflow is a sticky flag (until rst) that must never assert: it goes to an LED.
//
// Pipelined version (branch mig_pipeline). The old adapter walked every write through
// IDLE -> WLOAD -> WDATA -> WCMD -> WLOAD -> WDATA -> WCMD -> IDLE: 7 ui_clk, one command in flight.
// Now three small decoupled engines run side by side, so MIG sees data and commands back to back:
//   1. expander : pops mig_caf, pushes one {is_read, addr} entry per 128-bit half into a 4-deep queue (hq).
//   2. data     : pops mig_wdf and presents it on app_wdf_*, one beat per clock while app_wdf_rdy allows.
//                 A beat whose mask is FFFF (no byte written, e.g. the untouched half of a one-pixel write)
//                 is dropped (SKIP_MASKED) and its command is dropped with it. Each beat is logged, in
//                 order, in a tag queue (tq: 1 = skipped); dacc counts beats MIG has accepted but whose
//                 command is not issued yet.
//   3. issue    : takes the head of hq and loads app_en/app_cmd/app_addr, one command per clock while
//                 app_rdy allows. A write command is only presented after its data beat was ACCEPTED in an
//                 earlier clock (data before command, as before), a read needs a read credit (below).
// Ordering: commands reach MIG in exactly the mig_caf order and MIG runs them through its UI queue, as
//   before (the old adapter also had the previous command accepted before presenting the next one), so
//   hazard behavior is unchanged. Write data and commands stay paired in order.
// Read credit: inflight is now counted when a read command is loaded into app_*, not when MIG accepts
//   it: a little more conservative, never less.
// dbg_state (LED / ILA): [3] hq full, [2] read command on the UI, [1] write data or write command on the
//   UI (the LED1 'write activity' bit, as before), [0] hq not empty (commands waiting for MIG).
//=============================================================================
`default_nettype none
module MigUiAdapter #(
    parameter integer MAX_INFLIGHT = 32,   // read beats issued but not yet returned
    parameter         CREDIT_EN    = 1,    // 0 = old behavior (no read flow control), sim only
    parameter         SKIP_MASKED  = 1     // 1 = do not send a 128-bit half whose mask is FFFF (nothing to write)
)(
    input  wire         clk,               // ui_clk
    input  wire         rst,               // ui_clk_sync_rst (active high)

    // Command FIFO (FWFT) {cmd[2:0], addr[27:0]}
    output wire         caf_rd_en,
    input  wire         caf_valid,
    input  wire [30:0]  caf_dout,
    // Write-data FIFO (FWFT) {mask[15:0], data[127:0]}
    output wire         wdf_rd_en,
    input  wire         wdf_valid,
    input  wire [143:0] wdf_dout,
    // Read-data FIFO (write side)
    output wire         rdf_wr_en,
    output wire [127:0] rdf_din,
    input  wire         rdf_full,
    input  wire         rdf_prog_full,

    // MIG native UI (UG586)
    input  wire         init_calib_complete,
    output reg  [27:0]  app_addr,
    output reg  [2:0]   app_cmd,
    output reg          app_en,
    input  wire         app_rdy,
    output reg  [127:0] app_wdf_data,
    output reg  [15:0]  app_wdf_mask,
    output reg          app_wdf_wren,
    output wire         app_wdf_end,
    input  wire         app_wdf_rdy,
    input  wire [127:0] app_rd_data,
    input  wire         app_rd_data_valid,

    output reg          rdf_overflow,      // sticky: read beat arrived while mig_rdf was full
    output wire [3:0]   dbg_state
);
    localparam [2:0] CMD_WRITE = 3'b000, CMD_READ = 3'b001;
    localparam [27:0] HALF_OFFSET = 28'd8;  // 128 bits = 8 x 16-bit units

    assign app_wdf_end = app_wdf_wren;       // 4:1, BL8, x16: every write is a single beat

    // ---------------------------------------------------------------- half-command queue (hq)
    reg [28:0] hq [0:3];                     // {is_read, addr}
    reg [1:0]  hq_wp, hq_rp;
    reg [2:0]  hq_cnt;
    reg        half;                         // expander: next half to push (0 = first)
    wire       hq_full  = (hq_cnt == 3'd4);
    wire       hq_empty = (hq_cnt == 3'd0);

    wire       ex_push  = caf_valid && init_calib_complete && !hq_full;
    assign     caf_rd_en = ex_push && half;  // pop the request with its second half
    wire       caf_is_rd = (caf_dout[30:28] != CMD_WRITE);
    wire [28:0] ex_entry = {caf_is_rd, half ? (caf_dout[27:0] + HALF_OFFSET) : caf_dout[27:0]};

    wire [28:0] hq_head  = hq[hq_rp];
    wire        h_rd     = hq_head[28];

    // ---------------------------------------------------------------- tag queue (tq): one flag per mig_wdf beat
    reg [7:0]  tq;                           // 1 = beat skipped (mask FFFF), 8 deep
    reg [2:0]  tq_wp, tq_rp;
    reg [3:0]  tq_cnt;
    reg [3:0]  dacc;                         // beats accepted by MIG, command not yet issued
    wire       tq_room  = (tq_cnt < 4'd8);
    wire       tq_valid = (tq_cnt != 4'd0);
    wire       tq_skip  = tq[tq_rp];

    // ---------------------------------------------------------------- data engine
    wire wd_masked = SKIP_MASKED && (wdf_dout[143:128] == 16'hFFFF);
    wire dslot_free = !app_wdf_wren || app_wdf_rdy;
    wire d_skip = wdf_valid && tq_room && wd_masked;
    wire d_go   = wdf_valid && tq_room && !wd_masked && dslot_free;
    assign wdf_rd_en = d_skip || d_go;
    wire d_acc  = app_wdf_wren && app_wdf_rdy;

    // ---------------------------------------------------------------- issue engine
    reg [7:0]  inflight;                     // read beats issued, not yet returned
    wire read_credit = !CREDIT_EN || ((inflight < MAX_INFLIGHT) && !rdf_prog_full);
    wire slot_free   = !app_en || app_rdy;
    wire wr_skip = !hq_empty && !h_rd && tq_valid && tq_skip;
    wire wr_go   = !hq_empty && !h_rd && tq_valid && !tq_skip && (dacc != 4'd0) && slot_free;
    wire rd_go   = !hq_empty &&  h_rd && slot_free && read_credit;
    wire hq_pop  = wr_skip || wr_go || rd_go;
    wire tq_pop  = wr_skip || wr_go;

    // Read data goes straight into mig_rdf (one entry per beat, in order).
    assign rdf_wr_en = app_rd_data_valid;
    assign rdf_din   = app_rd_data;

    assign dbg_state = {hq_full, app_en && (app_cmd == CMD_READ),
                        app_wdf_wren || (app_en && (app_cmd == CMD_WRITE)), !hq_empty};

    always @(posedge clk) begin
        if (rst) begin
            inflight     <= 8'd0;
            rdf_overflow <= 1'b0;
        end else begin
            case ({rd_go, app_rd_data_valid})
                2'b10:   inflight <= inflight + 8'd1;
                2'b01:   inflight <= inflight - 8'd1;
                default: inflight <= inflight;
            endcase
            if (app_rd_data_valid && rdf_full) rdf_overflow <= 1'b1;
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            half <= 1'b0; hq_wp <= 2'd0; hq_rp <= 2'd0; hq_cnt <= 3'd0;
            tq_wp <= 3'd0; tq_rp <= 3'd0; tq_cnt <= 4'd0; dacc <= 4'd0;
            app_en <= 1'b0; app_cmd <= CMD_READ; app_addr <= 28'd0;
            app_wdf_wren <= 1'b0; app_wdf_data <= 128'd0; app_wdf_mask <= 16'hFFFF;
        end else begin
            // expander -> hq
            if (ex_push) begin
                hq[hq_wp] <= ex_entry;
                hq_wp     <= hq_wp + 2'd1;
                half      <= ~half;
            end
            hq_cnt <= hq_cnt + {2'b0, ex_push} - {2'b0, hq_pop};
            if (hq_pop) hq_rp <= hq_rp + 2'd1;

            // data engine -> app_wdf_*, tag queue
            if (dslot_free) app_wdf_wren <= d_go;
            if (d_go) begin
                app_wdf_data <= wdf_dout[127:0];
                app_wdf_mask <= wdf_dout[143:128];
            end
            if (wdf_rd_en) begin
                tq[tq_wp] <= d_skip;
                tq_wp     <= tq_wp + 3'd1;
            end
            if (tq_pop) tq_rp <= tq_rp + 3'd1;
            tq_cnt <= tq_cnt + {3'b0, wdf_rd_en} - {3'b0, tq_pop};
            dacc   <= dacc + {3'b0, d_acc} - {3'b0, wr_go};

            // issue engine -> app_en/app_cmd/app_addr
            if (slot_free) app_en <= wr_go || rd_go;
            if (wr_go || rd_go) begin
                app_cmd  <= rd_go ? CMD_READ : CMD_WRITE;
                app_addr <= hq_head[27:0];
            end
        end
    end
endmodule
`default_nettype wire
