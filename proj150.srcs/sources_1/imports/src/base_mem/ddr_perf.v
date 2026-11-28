`timescale 1ns/1ps
// ddr_perf: per-frame MIG UI counters, latched at VGA vsync, readable from the CPU clock.
//
// ADDR_MAP must match boards/arty/ip/mig_arty_a7_100.prj <UserMemoryAddressMap>:
//   "ROW_BANK_COLUMN"  app_addr = {rank[27], row[26:13], bank[12:10], col[9:0]}
//   "BANK_ROW_COLUMN"  app_addr = {rank[27], bank[26:24], row[23:10], col[9:0]}
// Row-miss / bank-change are computed from consecutive accepted commands (not MIG internals).
//
// CPU MMIO (see MemMapIO): 0x800000C0 PERF_CTRL  W bit0 = clear counters and unfreeze, bit1 = unfreeze;
//                                              R bit1 = frozen. Any write to HALT_VAL (proj7 'q') freezes the
//                                              latched frame so GIOS can read the last sweeper frame.
//                          0x800000C4 PERF_SEL   R/W index
//                          0x800000C8 PERF_DATA  R  latch[index] (handshake; GIOS sw then lw is plenty)
// Indices:
//   0  ID         32'hA150_0002, bit0 = 1 if ADDR_MAP is ROW_BANK_COLUMN
//   1  FRAME      completed frames since clear / reset
//   2  CYC        ui_clk cycles in the last complete frame
//   3  IDLE       cycles with no command and no write data presented
//   4  STALL_CMD  app_en && !app_rdy
//   5  STALL_WDF  app_wdf_wren && !app_wdf_rdy
//   6  WR_CMD     write commands accepted
//   7  RD_CMD     read commands accepted
//   8  ROW_MISS   accepted command, same bank as previous, different row
//   9  BANK_CHG   accepted command, different bank
//  10 RW_TURN     accepted command, read/write direction changed
//  11 BUSY        CYC - IDLE
`default_nettype none
module ddr_perf #(
    parameter ADDR_MAP = "ROW_BANK_COLUMN"
)(
    input  wire         clk_ui,
    input  wire         rst_ui,
    input  wire         vga_vs,          // VGA_VS_O, clk_pix domain
    input  wire         app_en,
    input  wire         app_rdy,
    input  wire         app_wdf_wren,
    input  wire         app_wdf_rdy,
    input  wire [2:0]   app_cmd,
    input  wire [27:0]  app_addr,

    input  wire         clk_cpu,
    input  wire         rst_cpu,
    input  wire [4:0]   sel,
    input  wire         req,             // toggle in clk_cpu: sample latch[sel] into data
    input  wire         clr,             // toggle in clk_cpu: clear counters
    input  wire         freeze,          // level in clk_cpu: hold the latched frame (set on proj7 halt)
    output reg  [31:0]  data
);
    localparam [2:0] CMD_WRITE = 3'b000, CMD_READ = 3'b001;
    localparam MAP_RBC = (ADDR_MAP == "ROW_BANK_COLUMN");

    wire [13:0] row  = MAP_RBC ? app_addr[26:13] : app_addr[23:10];
    wire [2:0]  bank = MAP_RBC ? app_addr[12:10] : app_addr[26:24];

    // ---- vsync (clk_pix) -> ui_clk, one pulse per frame (rising edge of VGA_VS_O)
    wire vs_ui;
    Synchronizer #(.Width(1)) sync_vs (.Clock(clk_ui), .async_signal(vga_vs), .sync_signal(vs_ui));
    reg vs_ui_d;
    always @(posedge clk_ui) vs_ui_d <= vs_ui;
    wire freeze_ui;
    Synchronizer #(.Width(1)) sync_frz (.Clock(clk_ui), .async_signal(freeze), .sync_signal(freeze_ui));
    wire frame_tick = vs_ui & ~vs_ui_d & ~freeze_ui;

    // ---- clear pulse clk_cpu -> ui_clk (toggle handshake)
    wire clr_ui_tog;
    Synchronizer #(.Width(1)) sync_clr (.Clock(clk_ui), .async_signal(clr), .sync_signal(clr_ui_tog));
    reg clr_ui_d;
    always @(posedge clk_ui) clr_ui_d <= clr_ui_tog;
    wire clr_tick = clr_ui_tog ^ clr_ui_d;

    wire cmd_acc = app_en && app_rdy;
    wire is_wr   = (app_cmd == CMD_WRITE);
    wire is_rd   = (app_cmd == CMD_READ);
    wire stall_c = app_en && !app_rdy;
    wire stall_d = app_wdf_wren && !app_wdf_rdy;
    wire idle    = !app_en && !app_wdf_wren;

    reg        have_prev;
    reg [13:0] prev_row;
    reg [2:0]  prev_bank;
    reg        prev_wr;

    reg [31:0] acc [0:11];
    reg [31:0] lat [0:11];
    integer k;

    wire row_miss = cmd_acc && have_prev && (bank == prev_bank) && (row != prev_row);
    wire bank_chg = cmd_acc && have_prev && (bank != prev_bank);
    wire rw_turn  = cmd_acc && have_prev && (is_wr != prev_wr);

    always @(posedge clk_ui) begin
        if (rst_ui || clr_tick) begin
            for (k = 0; k < 12; k = k + 1) begin
                acc[k] <= 32'd0;
                lat[k] <= 32'd0;
            end
            have_prev <= 1'b0;
        end else if (frame_tick) begin
            lat[0]  <= {16'hA150, 15'd1, MAP_RBC ? 1'b1 : 1'b0}; // ID, bit0 = RBC
            lat[1]  <= lat[1] + 32'd1;                 // FRAME
            lat[2]  <= acc[2];
            lat[3]  <= acc[3];
            lat[4]  <= acc[4];
            lat[5]  <= acc[5];
            lat[6]  <= acc[6];
            lat[7]  <= acc[7];
            lat[8]  <= acc[8];
            lat[9]  <= acc[9];
            lat[10] <= acc[10];
            lat[11] <= acc[2] - acc[3];                // BUSY = CYC - IDLE
            for (k = 2; k < 12; k = k + 1) acc[k] <= 32'd0;
            // count this cycle in the new frame
            acc[2] <= 32'd1;
            acc[3] <= {31'd0, idle};
            acc[4] <= {31'd0, stall_c};
            acc[5] <= {31'd0, stall_d};
            acc[6] <= {31'd0, cmd_acc && is_wr};
            acc[7] <= {31'd0, cmd_acc && is_rd};
            acc[8] <= {31'd0, row_miss};
            acc[9] <= {31'd0, bank_chg};
            acc[10]<= {31'd0, rw_turn};
        end else begin
            acc[2]  <= acc[2]  + 32'd1;
            acc[3]  <= acc[3]  + {31'd0, idle};
            acc[4]  <= acc[4]  + {31'd0, stall_c};
            acc[5]  <= acc[5]  + {31'd0, stall_d};
            acc[6]  <= acc[6]  + {31'd0, cmd_acc && is_wr};
            acc[7]  <= acc[7]  + {31'd0, cmd_acc && is_rd};
            acc[8]  <= acc[8]  + {31'd0, row_miss};
            acc[9]  <= acc[9]  + {31'd0, bank_chg};
            acc[10] <= acc[10] + {31'd0, rw_turn};
        end
        if (cmd_acc) begin
            have_prev <= 1'b1;
            prev_row  <= row;
            prev_bank <= bank;
            prev_wr   <= is_wr;
        end
    end

    // ---- CPU read handshake: req is a toggle. Capture latch[sel] into hold, then ack.
    wire [4:0] sel_ui;
    wire       req_ui;
    Synchronizer #(.Width(5)) sync_sel (.Clock(clk_ui), .async_signal(sel), .sync_signal(sel_ui));
    // sel and req change in the same clk_cpu cycle; hold req back 3 clk_cpu cycles so sel is settled
    reg [2:0] req_pipe;
    always @(posedge clk_cpu) req_pipe <= {req_pipe[1:0], req};
    Synchronizer #(.Width(1)) sync_req (.Clock(clk_ui), .async_signal(req_pipe[2]), .sync_signal(req_ui));
    reg req_ui_d, ack_ui; reg [1:0] ack_wait;
    reg [31:0] hold;
    always @(posedge clk_ui) begin
        if (rst_ui) begin
            req_ui_d <= 1'b0; ack_ui <= 1'b0; ack_wait <= 2'd0; hold <= 32'd0;
        end else begin
            req_ui_d <= req_ui;
            if (req_ui ^ req_ui_d) begin
                hold     <= (sel_ui <= 5'd11) ? lat[sel_ui] : 32'hDEAD5E10;
                ack_wait <= 2'd2;
            end else if (ack_wait != 2'd0) begin
                ack_wait <= ack_wait - 2'd1;
                if (ack_wait == 2'd1) ack_ui <= ~ack_ui;
            end
        end
    end

    // Delay the data/ack crossing: hold is stable before ack is seen on clk_cpu.
    wire ack_cpu;
    Synchronizer #(.Width(1)) sync_ack (.Clock(clk_cpu), .async_signal(ack_ui), .sync_signal(ack_cpu));
    reg ack_cpu_d;
    always @(posedge clk_cpu) begin
        if (rst_cpu) begin
            ack_cpu_d <= 1'b0; data <= 32'd0;
        end else begin
            ack_cpu_d <= ack_cpu;
            if (ack_cpu ^ ack_cpu_d) data <= hold;
        end
    end
endmodule
`default_nettype wire
